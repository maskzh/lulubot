import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 会话列表：Bot 与群聊按侧栏顺序混排，显示运行状态与最近一条回复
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
            }
            // 长按拖动排序（与 Mac 侧栏共用 `EngineMirror.moveRail`）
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
        .toolbarTitleDisplayMode(.inline)
        .background(
            BotListToolbarBridge(
                status: ServerConnectionStatus(session: session),
                canCreate: session.remoteConnected == true && !creatableAgents.isEmpty,
                onOpenSettings: { isShowingSettings = true },
                createMenu: createMenuModel
            )
            .allowsHitTesting(false)
        )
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

    private func create(agent: ExternalAgent) {
        Task {
            if let bot = await session.createBot(.createBot(agent: agent)) { onSelectConversation(bot.id) }
        }
    }

    /// 新建菜单：各可用 Agent（品牌图标保留原色）；Bot 足够多时提供新建群聊
    private func createMenuModel() -> MenuModel {
        var elements: [MenuElement] = [
            .group(title: L("新建 Bot", "New Bot"), creatableAgents.map { agent in
                .action(title: agent.name, icon: .assetImage(AgentBrandIcon.imageName(for: agent))) {
                    create(agent: agent)
                }
            })
        ]
        if mirror.bots.count >= BotGroup.minMembers {
            elements.append(.action(title: L("新建群聊", "New Group"), icon: .systemImage("person.2")) {
                isShowingNewGroup = true
            })
        }
        return MenuModel(elements: elements)
    }

    /// 还没拿到首份快照时的居中空状态：连接中、断开重连或被拒绝，异常时给出去服务器设置的入口
    @ViewBuilder
    private var connectionPlaceholder: some View {
        if let reason = session.remoteRejection {
            ContentUnavailableView {
                Label(L("无法连接", "Can't Connect"), systemImage: ServerConnectionStatus.warningSymbol)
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
        let agent = mirror.agent(for: bot)
        return ConversationRow(
            title: bot.name,
            subtitle: subtitle(for: bot, status: status),
            date: lastActivity(of: bot.id),
            unreadCount: mirror.unreadCount(for: bot.id)
        ) {
            BotAvatar(bot: bot, size: Self.avatarSize, status: status.state)
        } titleAccessory: {
            if let agent {
                AgentBrandIcon(agent: agent, size: BotListRowMetrics.agentIconSize)
                    .accessibilityLabel(agent.name)
            }
            BotScheduleBadge(
                enabledCount: mirror.enabledScheduleCount(for: bot),
                alertLevel: mirror.scheduleAlertLevel(for: bot)
            )
        }
    }

    private func row(_ group: BotGroup) -> some View {
        let members = mirror.members(of: group)
        let busy = mirror.busyMembers(of: group)
        return ConversationRow(
            title: group.name,
            subtitle: groupSubtitle(group, members: members, busy: busy.map(\.bot)),
            date: lastActivity(of: group.id),
            unreadCount: mirror.unreadCount(for: group.id)
        ) {
            GroupAvatar(members: members, size: Self.avatarSize, isBusy: !busy.isEmpty)
        } titleAccessory: {
            EmptyView()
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

/// iOS 首页导航栏原生按钮桥接：左右统一用系统原生 `UIBarButtonItem(image:)`，
/// 确保左侧设置图标与右侧 `+` 在尺寸、字重、玻璃透亮度和正圆外形上完全一致；右侧菜单用 deferred 构建避免被 SwiftUI 刷新打断
private struct BotListToolbarBridge: UIViewControllerRepresentable {
    let status: ServerConnectionStatus
    let canCreate: Bool
    let onOpenSettings: () -> Void
    let createMenu: @MainActor () -> MenuModel

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.sync(
            status: status,
            canCreate: canCreate,
            onOpenSettings: onOpenSettings,
            createMenu: createMenu
        )
    }

    @MainActor
    final class Controller: UIViewController {
        /// 连接中转圈按钮的固定边长（与系统栏位图标同高，保持圆形玻璃）
        private static let connectingSpinnerSide: CGFloat = 24

        private var lastStatus: ServerConnectionStatus?
        private var currentStatus: ServerConnectionStatus = .connecting
        private var canCreate = false
        private var onOpenSettings: () -> Void = {}
        private var createMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var rightItem: UIBarButtonItem?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyIfAttached(forceLeft: true)
        }

        func sync(
            status: ServerConnectionStatus,
            canCreate: Bool,
            onOpenSettings: @escaping () -> Void,
            createMenu: @escaping @MainActor () -> MenuModel
        ) {
            self.currentStatus = status
            self.canCreate = canCreate
            self.onOpenSettings = onOpenSettings
            self.createMenu = createMenu
            applyIfAttached(forceLeft: false)
        }

        private func applyIfAttached(forceLeft: Bool) {
            guard let navItem = parent?.navigationItem else { return }

            if forceLeft || lastStatus != currentStatus || navItem.leftBarButtonItem == nil {
                lastStatus = currentStatus
                navItem.leftBarButtonItem = makeLeftItem(for: currentStatus)
            }

            if rightItem == nil {
                let item = UIBarButtonItem(
                    image: UIImage(systemName: "plus"),
                    menu: UIMenu(children: [
                        UIDeferredMenuElement.uncached { [weak self] completion in
                            let build: @MainActor () -> [UIMenuElement] = {
                                guard let self else { return [] }
                                return NativeMenuBuilder.uiMenu(self.createMenu()).children
                            }
                            if Thread.isMainThread {
                                MainActor.assumeIsolated { completion(build()) }
                            } else {
                                DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                            }
                        }
                    ])
                )
                item.accessibilityLabel = L("新建 Bot", "New Bot")
                rightItem = item
            }
            rightItem?.isEnabled = canCreate
            if navItem.rightBarButtonItem !== rightItem {
                navItem.rightBarButtonItem = rightItem
            }
        }

        private func makeLeftItem(for status: ServerConnectionStatus) -> UIBarButtonItem {
            let item: UIBarButtonItem
            switch status {
            case .connecting:
                let button = UIButton(type: .system)
                button.frame = CGRect(x: 0, y: 0, width: Self.connectingSpinnerSide, height: Self.connectingSpinnerSide)
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.isUserInteractionEnabled = false
                spinner.translatesAutoresizingMaskIntoConstraints = false
                spinner.startAnimating()
                button.addSubview(spinner)
                // 系统导航栏会把 customView 拉伸到玻璃圆尺寸，用约束让转圈始终居中
                NSLayoutConstraint.activate([
                    spinner.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                    spinner.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                ])
                button.addAction(UIAction { [weak self] _ in self?.onOpenSettings() }, for: .touchUpInside)
                item = UIBarButtonItem(customView: button)
            case .connected:
                let image = UIImage(
                    systemName: ServerSettingsView.symbolName,
                    withConfiguration: UIImage.SymbolConfiguration.preferringMonochrome()
                )
                item = UIBarButtonItem(image: image, primaryAction: UIAction { [weak self] _ in self?.onOpenSettings() })
            case .disconnected, .rejected:
                let image = UIImage(systemName: ServerConnectionStatus.warningSymbol)
                item = UIBarButtonItem(image: image, primaryAction: UIAction { [weak self] _ in self?.onOpenSettings() })
            }
            item.accessibilityLabel = status == .connected ? L("设置", "Settings") : status.title
            return item
        }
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
    /// 标题右侧 Agent 品牌图标尺寸（略小于标题字高，与定时任务胶囊协调）
    static let agentIconSize: CGFloat = DS.FontSize.sm
}

/// 会话列表的一行（对齐 Apple「信息」App 节奏）：头像、标题行（含名称、附带图标与右侧时间），下方固定两行摘要与右侧未读胶囊
private struct ConversationRow<Avatar: View, TitleAccessory: View>: View {
    let title: String
    let subtitle: String
    let date: Date?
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
                        titleAccessory
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let date {
                        Text(ChatTimeFormat.listStamp(date))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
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
