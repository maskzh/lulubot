import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 会话列表：Bot 与群聊按侧栏顺序（置顶在前）混排，显示运行状态与最近一条回复
struct BotListView: View {
    @Bindable var state: MobileState
    let session: EngineSession
    let onSelectConversation: (String) -> Void
    let onOpenConversationFromRoot: (String) -> Void
    @State private var isShowingSettings = false
    @State private var isShowingNewGroup = false
    @State private var didOpenDebugInitialBot = false

    private static var avatarSize: CGFloat { BotListRowMetrics.avatarSize }
    private static var rowInsets: EdgeInsets { BotListRowMetrics.rowInsets }
    /// 服务器按钮图标的固定尺寸：各状态图标宽窄不一，统一外框避免切换状态时按钮抖动
    private static let serverIconSize: CGFloat = 24

    private var mirror: EngineMirror { session.mirror }

    /// 调试构建：环境变量 LULUBOT_DEBUG_OPEN_BOT 指定启动后直接打开的 Bot（截图验收用）
    private static var debugInitialBotId: String? {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_OPEN_BOT"]
        #else
        nil
        #endif
    }

    private var creatableAgents: [ExternalAgent] { mirror.creatableAgents }

    private var targets: [ChatTarget] {
        mirror.railIds.compactMap(mirror.target(for:))
    }

    var body: some View {
        List {
            ForEach(targets) { target in
                Button {
                    onSelectConversation(target.id)
                } label: {
                    switch target {
                    case .bot(let bot): row(bot)
                    case .group(let group): row(group)
                    }
                }
                .tint(.primary)
                .listRowInsets(Self.rowInsets)
                // 列表顶部不画分隔线
                .listRowSeparator(.hidden, edges: target.id == targets.first?.id ? .top : [])
                // 同「信息」App：右滑置顶（纯文字抽屉按钮），长按菜单也能置顶
                .swipeActions(edge: .leading) {
                    pinButton(target, showsIcon: false).tint(.yellow)
                }
                .contextMenu {
                    pinButton(target)
                    if mirror.unreadCount(for: target.id) > 0 {
                        Button(L("标为已读", "Mark as Read"), systemImage: "envelope.open") {
                            session.markRead(conversationId: target.id)
                        }
                    } else if mirror.canMarkUnread(target.id) {
                        Button(L("标为未读", "Mark as Unread"), systemImage: "envelope.badge") {
                            session.markUnread(conversationId: target.id)
                        }
                    }
                }
            }
            // 长按拖动排序：不分置顶区，拖动过的会话自动取消置顶（与 Mac 侧栏同一规则）
            .onMove { source, destination in
                if let request = mirror.moveRail(fromOffsets: source, toOffset: destination) { session.perform(request) }
            }
        }
        .listStyle(.plain)
        .overlay {
            if !mirror.hasLoadedSnapshot, targets.isEmpty {
                connectionPlaceholder
            } else if mirror.hasLoadedSnapshot, targets.isEmpty {
                ContentUnavailableView(
                    L("还没有 Bot", "No Bots Yet"),
                    systemImage: "person.crop.circle.badge.plus",
                    description: Text(L("点右上角 + 新建一个 Bot", "Tap + to create a Bot"))
                )
            }
        }
        .navigationTitle(L10n.appName)
        .toolbarTitleDisplayMode(.inlineLarge)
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
                .tint(.primary)
                .disabled(session.remoteConnected != true || creatableAgents.isEmpty)
            }
            ToolbarItem(placement: .topBarTrailing) {
                // 连接状态直接画在服务器按钮上：正常为服务器图标，连接中转圈，异常为警示图标
                Button { isShowingSettings = true } label: { serverButtonLabel }
            }
        }
        // 拿到快照（含冷启动本地缓存）后把会话交给分享与控制中心
        .onChange(of: mirror.hasLoadedSnapshot, initial: true) { _, loaded in
            if loaded {
                ConversationShortcuts.save(mirror)
                if !didOpenDebugInitialBot, let id = Self.debugInitialBotId {
                    didOpenDebugInitialBot = true
                    onOpenConversationFromRoot(id)
                }
            }
        }
        // 控制中心点了某个 Bot：直接进入它的对话
        .onChange(of: NavigationRequest.shared.conversationId, initial: true) { _, id in
            guard let id else { return }
            onOpenConversationFromRoot(id)
            NavigationRequest.shared.conversationId = nil
        }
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
                        if let group = await session.createGroup(draft) { onSelectConversation(group.id) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func pinButton(_ target: ChatTarget, showsIcon: Bool = true) -> some View {
        let pinned = mirror.isPinned(target.id)
        let title = pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin")
        if showsIcon {
            Button(title, systemImage: pinned ? "pin.slash" : "pin") {
                if let request = mirror.togglePin(target.id) { session.perform(request) }
            }
        } else {
            Button(title) {
                if let request = mirror.togglePin(target.id) { session.perform(request) }
            }
        }
    }

    private func create(agent: ExternalAgent) {
        Task {
            if let bot = await session.createBot(.createBot(agent: agent)) { onSelectConversation(bot.id) }
        }
    }

    /// 服务器按钮的状态：图标与无障碍说明
    private var serverStatus: (symbol: String, title: String) {
        if let reason = session.remoteRejection {
            return ("exclamationmark.triangle.fill", L("无法连接：\(reason)", "Can't connect: \(reason)"))
        }
        switch session.remoteConnected {
        case true?: return (ServerSettingsView.symbolName, L("设置", "Settings"))
        case false?: return ("exclamationmark.triangle.fill", L("连接已断开，正在重连", "Disconnected, reconnecting"))
        case nil: return (ServerSettingsView.symbolName, L("正在连接", "Connecting"))
        }
    }

    /// 正常为服务器图标，连接中转圈，断开或被拒绝为警示图标（工具栏统一单色）；各状态同一尺寸
    private var serverButtonLabel: some View {
        let status = serverStatus
        // 不用 Label：工具栏里图标不是图片（转圈）时会改显示文字标题；文字只作读屏说明
        return Group {
            if session.remoteConnected == nil, session.remoteRejection == nil {
                ProgressView()
            } else {
                Image(systemName: status.symbol)
            }
        }
        .frame(width: Self.serverIconSize, height: Self.serverIconSize)
        .accessibilityLabel(status.title)
    }

    /// 还没拿到首份快照时的居中空状态：连接中、断开重连或被拒绝，异常时给出去服务器设置的入口
    @ViewBuilder
    private var connectionPlaceholder: some View {
        if let reason = session.remoteRejection {
            ContentUnavailableView {
                Label(L("无法连接", "Can't Connect"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason)
            } actions: {
                Button(L("设置", "Settings")) { isShowingSettings = true }
            }
        } else if session.remoteConnected == false {
            ContentUnavailableView {
                Label(L("连接已断开", "Disconnected"), systemImage: "wifi.exclamationmark")
            } description: {
                Text(L("正在重新连接 \(state.address)", "Reconnecting to \(state.address)"))
            } actions: {
                Button(L("设置", "Settings")) { isShowingSettings = true }
            }
        } else {
            ContentUnavailableView {
                Text(L("正在连接", "Connecting"))
            } description: {
                Text(state.address)
            }
        }
    }

    private func row(_ bot: Bot) -> some View {
        let status = mirror.status(of: bot)
        return ConversationRow(
            title: bot.name,
            subtitle: subtitle(for: bot, status: status),
            date: lastActivity(of: bot.id),
            isPinned: bot.isPinned,
            unreadCount: mirror.unreadCount(for: bot.id)
        ) {
            BotAvatar(bot: bot, size: Self.avatarSize, status: status.state)
        }
    }

    private func row(_ group: BotGroup) -> some View {
        let members = mirror.members(of: group)
        let busy = mirror.busyMembers(of: group)
        return ConversationRow(
            title: group.name,
            subtitle: groupSubtitle(group, members: members, busy: busy.map(\.bot)),
            date: lastActivity(of: group.id),
            isPinned: group.isPinned,
            unreadCount: mirror.unreadCount(for: group.id)
        ) {
            GroupAvatar(members: members, size: Self.avatarSize, isBusy: !busy.isEmpty)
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

    /// 工作中（仍有待回复任务）或等待处理时显示状态说明，否则显示最近一条回复
    private func subtitle(for bot: Bot, status: BotRuntimeStatus) -> String {
        if status.state == .blocked || (status.state == .working && mirror.earliestPendingByBot[bot.id] != nil) {
            return status.message ?? status.state.title
        }
        let latest = mirror.tasks(for: bot.id).last
        guard let text = latest?.reply?.text ?? latest?.postReplies.last?.text else {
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
    /// 标题行右侧元信息（置顶图钉、时间）之间的紧凑间距
    static let headerMetaSpacing: CGFloat = 4
}

/// 会话列表的一行（对齐 Apple「信息」App 节奏）：头像、标题行右侧置顶/时间，下方固定两行摘要与右侧未读胶囊
private struct ConversationRow<Avatar: View>: View {
    let title: String
    let subtitle: String
    let date: Date?
    let isPinned: Bool
    let unreadCount: Int
    @ViewBuilder let avatar: Avatar

    var body: some View {
        HStack(alignment: .center, spacing: BotListRowMetrics.avatarTextSpacing) {
            avatar
            VStack(alignment: .leading, spacing: BotListRowMetrics.titleSubtitleSpacing) {
                HStack(alignment: .center, spacing: BotListRowMetrics.trailingMetaSpacing) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isPinned || date != nil {
                        HStack(alignment: .center, spacing: BotListRowMetrics.headerMetaSpacing) {
                            if isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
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
