import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 顶栏共用尺寸与按钮宽度
enum ChatTopBarMetrics {
    /// 顶栏总高度：上边距 + 胶囊高度（与 unified 标题栏同高）
    static var height: CGFloat { WindowLayout.edgeVerticalInset + WindowLayout.controlHeight }
    /// 顶栏右侧玻璃胶囊里置顶 / 会话 / 更多按钮的统一宽度
    static let pillButtonWidth: CGFloat = 34
    /// 顶栏右侧「会话」按钮图标（与 iOS 聊天页保持一致）
    static let threadSymbolName = "text.bubble"
}

/// 顶栏通用版式：贴窗口顶部并按 DS 边距摆放，不叠加窗口圆角安全区
struct ChatTopBarChrome: ViewModifier {
    let context: ChatWindowContext

    func body(content: Content) -> some View {
        content
            .padding(.top, WindowLayout.edgeVerticalInset)
            .padding(.horizontal, WindowLayout.edgeHorizontalInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.remoteFiles, context.remoteFiles)
    }
}

/// 窗口级快捷键一览宿主：主窗口与独立窗口各挂一份，停留在任何目的地时 ⌘/ 都能打开
struct ShellShortcutsHost: View {
    let state: AppState
    let context: ChatWindowContext

    @State private var isPresented = false

    var body: some View {
        let _ = state.clientPreferences.language
        Color.clear
            .onChange(of: context.shortcutsToggle) { _, _ in isPresented.toggle() }
            .sheet(isPresented: $isPresented) {
                ShortcutsReferenceSheet(
                    quickEntryDisplay: state.quickEntryHotKey?.display ?? L("未设置", "Not Set"),
                    rexInstalled: state.isRexInstalled,
                    onClose: { isPresented = false }
                )
            }
    }
}

/// 顶栏系统权限警告按钮（放在玻璃容器内保持与其他玻璃按钮一致的按压反馈）
struct TopBarPermissionButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "exclamationmark.triangle")
                .font(.body.weight(.medium))
                .foregroundStyle(.orange)
                .frame(width: WindowLayout.controlHeight, height: WindowLayout.controlHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(L("缺少系统权限", "Missing Permissions"))
        .help(L("缺少系统权限", "Missing Permissions"))
    }
}

/// 顶栏左侧返回项目主页按钮（项目上下文聊天页显示）
struct TopBarBackToProjectButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.backward")
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: WindowLayout.controlHeight, height: WindowLayout.controlHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(L("返回项目主页", "Back to Project Home"))
        .help(L("返回项目主页", "Back to Project Home"))
    }
}

/// 会话顶栏（对话面板）：无底色会话标题、返回项目主页、Bot 信息、权限提示、置顶与 ⌘K 更多菜单
struct ConversationTopBar: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions

    @State private var isBotInfoPresented = false
    @State private var moreMenuAnchor = NativeMenuAnchorBox()
    @State private var threadMenuAnchor = NativeMenuAnchorBox()
    /// 顶栏右侧「会话」按钮的菜单锚点
    @State private var moreThreadMenuAnchor = NativeMenuAnchorBox()
    @State private var pendingMakeLeadBot: Bot?
    @State private var pendingDeleteBot: Bot?
    @State private var pendingRenameThread: BotThread?
    @State private var renameThreadTitle = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let _ = state.clientPreferences.language
        return bar
            .modifier(ChatTopBarChrome(context: context))
            .modifier(TopBarDialogsModifier(
                state: state,
                connection: context.connection,
                ref: context.ref,
                onDeleted: actions.onBotDeleted,
                pendingMakeLeadBot: $pendingMakeLeadBot,
                pendingDeleteBot: $pendingDeleteBot
            ))
            .alert(
                L("重命名会话", "Rename Session"),
                isPresented: Binding(
                    get: { pendingRenameThread != nil },
                    set: { if !$0 { pendingRenameThread = nil } }
                ),
                presenting: pendingRenameThread
            ) { thread in
                TextField(L("会话名称", "Session Name"), text: $renameThreadTitle)
                Button(L("取消", "Cancel"), role: .cancel) { pendingRenameThread = nil }
                Button(L("确定", "OK")) {
                    if let connection = context.connection {
                        state.renameThread(thread, to: renameThreadTitle, on: connection)
                    }
                    pendingRenameThread = nil
                }
            }
            .onChange(of: context.moreMenuToggle) { _, _ in presentMoreMenu() }
            .onChange(of: context.botInfoToggle) { _, _ in isBotInfoPresented.toggle() }
    }

    /// 无底色标题 + 两侧玻璃控件，三栏左右等宽侧槽保证短标题居中、长标题截断且不重叠
    private var bar: some View {
        // 三栏包进同一个玻璃容器合并采样：左右侧槽等宽，短标题居中、长标题吃满中间并自然截断
        GlassEffectContainer(spacing: DS.Spacing.xl) {
            HStack(spacing: DS.Spacing.xl) {
                HStack(spacing: 0) {
                    if context.showsBackToProjectHome {
                        TopBarBackToProjectButton { state.backToProjectHome() }
                    }
                }
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
                if let target = context.target {
                    // 标题优先占用空间：长标题吃满左右按钮之间的剩余宽度并自然截断，短标题居中
                    sessionHeaderButton(target)
                        .layoutPriority(1)
                }
                HStack(spacing: DS.Spacing.md) {
                    if !state.missingPermissions.isEmpty {
                        TopBarPermissionButton(action: actions.onShowPermissions)
                    }
                    trailingControls
                }
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    /// 聊天页顶栏中部无底色会话标题：点击弹出 Bot 详情，悬停铺共享浅底，右键保留窗口与终端入口
    private func sessionHeaderButton(_ target: ChatTarget) -> some View {
        let connection = context.connection
        return Button { isBotInfoPresented.toggle() } label: {
            if let connection {
                let mirror = connection.session.mirror
                let threadItems = ThreadSwitcherPresentation(mirror: mirror, bot: target.bot, threadId: target.thread.id).items
                BotSessionHeader(
                    bot: target.bot,
                    status: mirror.status(of: target.thread, bot: target.bot),
                    agent: mirror.agent(for: target.bot),
                    threadTitle: target.thread.isDefault ? nil : target.thread.title,
                    modelSummary: mirror.modelSummary(for: target.bot),
                    enabledScheduleCount: state.enabledScheduleCount(for: target.bot, on: connection),
                    scheduleAlertLevel: state.scheduleAlertLevel(for: target.bot, on: connection),
                    scheduleAlertSummary: state.scheduleAlertSummary(for: target.bot, on: connection),
                    openThreadCount: threadItems.count,
                    hasOtherThreadActivity: threadItems.contains {
                        $0.thread.id != target.thread.id && ($0.isBusy || $0.unreadCount > 0)
                    }
                )
                .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
                .padding(.trailing, DS.Control.sessionHeaderTrailingPadding)
                .frame(height: WindowLayout.controlHeight)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .popover(isPresented: $isBotInfoPresented, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            if let connection {
                BotInfoPopover(
                    botId: target.bot.id,
                    connection: connection,
                    state: state,
                    onRequestMakeLead: { bot in
                        isBotInfoPresented = false
                        pendingMakeLeadBot = bot
                    },
                    onRequestDelete: { bot in
                        isBotInfoPresented = false
                        pendingDeleteBot = bot
                    }
                )
            }
        }
        .nativeContextActions { contextActions(for: target, connection: connection) }
    }

    /// 顶栏会话标题的右键菜单：新窗口、终端 / Rex 入口
    private func contextActions(for target: ChatTarget, connection: MacConnection?) -> MenuModel {
        var elements: [MenuElement] = []
        if let onOpenWindow = actions.onOpenWindow, let ref = context.ref {
            elements.append(.action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                onOpenWindow(ref)
            })
        }
        if let onFocusInMainWindow = actions.onFocusInMainWindow, let ref = context.ref {
            elements.append(.action(title: L("在主窗口中打开", "Open in Main Window"), icon: .systemImage("macwindow")) {
                onFocusInMainWindow(ref)
            })
        }
        if let connection {
            switch state.sessionTerminalEntry(for: connection) {
            case .rex:
                elements.append(.action(title: L("在 Rex 中打开会话", "Open Session in Rex"), icon: .systemImage(SessionTerminalEntry.symbolName)) {
                    state.openInRex(for: target.thread, owner: target.bot, connection: connection)
                })
            case .terminal:
                elements.append(.action(title: L("在终端中打开会话", "Open Session in Terminal"), icon: .systemImage(SessionTerminalEntry.symbolName)) {
                    state.openAttachInTerminal(for: target.thread, owner: target.bot, connection: connection)
                })
            }
        }
        return MenuModel(elements: elements)
    }

    /// 在话题切换按钮处弹出当前 Bot 的开放话题菜单（仅私聊话题提供）
    private func presentThreadMenu(for target: ChatTarget, connection: MacConnection, anchor: NativeMenuAnchorBox? = nil) {
        let mirror = connection.session.mirror
        guard mirror.allowsThreadSwitching(threadId: target.thread.id) else { return }
        let model = ThreadSwitcherMenu.model(
            items: mirror.switchItems(for: target.bot),
            currentThreadId: target.thread.id,
            onSelect: { thread in
                state.selectConversation(ConversationRef(serverId: connection.id, conversationId: thread.id))
            },
            onNewThread: {
                state.startNewThread(for: target.bot, from: target.thread.id, on: connection)
            },
            onRenameCurrent: {
                renameThreadTitle = target.thread.title
                pendingRenameThread = target.thread
            },
            onCloseCurrent: {
                if isBotInfoPresented { isBotInfoPresented = false }
                state.closeThread(target.thread, on: connection)
            }
        )
        NativeMenuPresenter.present(model, from: anchor ?? threadMenuAnchor, placement: .belowTrailing)
    }

    /// 顶栏右侧「会话」按钮：位于「更多」左侧，与其共享同一玻璃胶囊
    private func threadButton(for target: ChatTarget, connection: MacConnection) -> some View {
        Button {
            presentThreadMenu(for: target, connection: connection, anchor: moreThreadMenuAnchor)
        } label: {
            Image(systemName: ChatTopBarMetrics.threadSymbolName)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: ChatTopBarMetrics.pillButtonWidth, height: WindowLayout.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .nativeMenuAnchor(moreThreadMenuAnchor)
        .accessibilityLabel(L("会话", "Sessions"))
        .help(L("会话", "Sessions"))
    }

    @ViewBuilder
    private var trailingControls: some View {
        if context.isStandalone, let onTogglePin = actions.onTogglePin {
            let isPinned = context.isPinned
            HStack(spacing: DS.Spacing.md) {
                HStack(spacing: DS.Spacing.xxs) {
                    Button(action: onTogglePin) {
                        Image(systemName: isPinned ? "pin.fill" : "pin")
                            .font(.callout.weight(.medium))
                            .rotationEffect(.degrees(45))
                            .foregroundStyle(isPinned ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.primary))
                            .animation(DS.Motion.resolve(DS.Motion.quick, reduceMotion: reduceMotion), value: isPinned)
                            .frame(width: ChatTopBarMetrics.pillButtonWidth, height: WindowLayout.controlHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isPinned ? L("取消置顶", "Unpin Window") : L("置于最前", "Pin on Top"))
                    .help(isPinned ? L("取消置顶 (⌥⌘P)", "Unpin Window (⌥⌘P)") : L("置于最前 (⌥⌘P)", "Pin on Top (⌥⌘P)"))

                    if let target = context.target, let connection = context.connection,
                       ThreadSwitcherPresentation(mirror: connection.session.mirror, bot: target.bot, threadId: target.thread.id).allowsThreadSwitching {
                        threadButton(for: target, connection: connection)
                    }
                    sessionMoreButton()
                }
                .padding(.horizontal, DS.Spacing.xs)
                .frame(height: WindowLayout.controlHeight)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
        } else {
            HStack(spacing: DS.Spacing.xxs) {
                if let target = context.target, let connection = context.connection,
                   ThreadSwitcherPresentation(mirror: connection.session.mirror, bot: target.bot, threadId: target.thread.id).allowsThreadSwitching {
                    threadButton(for: target, connection: connection)
                }
                sessionMoreButton()
            }
            .padding(.horizontal, DS.Spacing.xs)
            .frame(height: WindowLayout.controlHeight)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    /// 普通会话顶栏「更多」按钮（与左侧「会话」共享同一玻璃胶囊）
    private func sessionMoreButton() -> some View {
        Button { presentMoreMenu() } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: ChatTopBarMetrics.pillButtonWidth, height: WindowLayout.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .nativeMenuAnchor(moreMenuAnchor)
        .accessibilityLabel(L("更多", "More"))
        .help(L("更多 (⌘K)", "More (⌘K)"))
    }

    /// 在「更多」按钮处弹出原生菜单（⌘K 与点按共用）
    private func presentMoreMenu() {
        guard let target = context.target, let ref = context.ref else { return }
        NativeMenuPresenter.present(moreMenuModel(for: target, ref: ref), from: moreMenuAnchor, placement: .belowTrailing)
    }

    /// 更多菜单：窗口入口、终端 / Rex 与清空上下文（制品统一收口到左侧栏底部「制品」入口）
    private func moreMenuModel(for target: ChatTarget, ref: ConversationRef) -> MenuModel {
        let openModifiers: MenuKeyModifiers = [.command, .option]
        let connection = context.connection
        var elements: [MenuElement] = []
        if context.isStandalone {
            elements.append(.action(
                title: L("在主窗口中打开", "Open in Main Window"),
                icon: .systemImage("macwindow"),
                keyEquivalent: "o",
                keyEquivalentModifiers: openModifiers
            ) {
                actions.onFocusInMainWindow?(ref)
            })
        } else {
            elements.append(.action(
                title: L("在新窗口中打开", "Open in New Window"),
                icon: .systemImage("macwindow.badge.plus"),
                keyEquivalent: "o",
                keyEquivalentModifiers: openModifiers
            ) {
                actions.onOpenWindow?(ref)
            })
        }

        let bot = target.bot
        switch state.sessionTerminalEntry(for: connection) {
        case .rex:
            elements.append(.action(
                title: L("在 Rex 中打开会话", "Open in Rex"),
                icon: .systemImage(SessionTerminalEntry.symbolName),
                keyEquivalent: "t",
                keyEquivalentModifiers: openModifiers
            ) {
                state.openInRex(for: target.thread, owner: bot, connection: connection)
            })
        case .terminal:
            elements.append(.action(
                title: L("在终端中打开会话", "Open in Terminal"),
                icon: .systemImage(SessionTerminalEntry.symbolName),
                keyEquivalent: "t",
                keyEquivalentModifiers: openModifiers
            ) {
                state.openAttachInTerminal(for: target.thread, owner: bot, connection: connection)
            })
        }
        if target.thread.isDefault {
            elements.append(.action(
                title: L("清空上下文", "Clear Context"),
                icon: .systemImage("arrow.counterclockwise")
            ) {
                state.resetBotContext(bot, on: connection)
            })
        }
        return MenuModel(elements: elements)
    }
}

/// 顶栏的 Lead / 删除确认对话框（拆分出来避免 SwiftUI 超长表达式类型检查超时）
private struct TopBarDialogsModifier: ViewModifier {
    @Bindable var state: AppState
    let connection: MacConnection?
    let ref: ConversationRef?
    let onDeleted: (ConversationRef) -> Void
    @Binding var pendingMakeLeadBot: Bot?
    @Binding var pendingDeleteBot: Bot?

    func body(content: Content) -> some View {
        content
            .alert(
                L("将「\(pendingMakeLeadBot?.name ?? "")」设为总管？", "Set \"\(pendingMakeLeadBot?.name ?? "")\" as Lead?"),
                isPresented: Binding(get: { pendingMakeLeadBot != nil }, set: { if !$0 { pendingMakeLeadBot = nil } }),
                presenting: pendingMakeLeadBot
            ) { target in
                Button(L("设为总管", "Set as Lead")) {
                    state.makeLead(target, on: connection)
                    pendingMakeLeadBot = nil
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingMakeLeadBot = nil }
            } message: { target in
                Text(L("当前总管会转为普通成员，由「\(target.name)」接任总管。", "The current Lead will become a regular member, and \"\(target.name)\" will become the new Lead."))
            }
            .confirmationDialog(
                L("删除「\(pendingDeleteBot?.name ?? "")」？", "Delete \"\(pendingDeleteBot?.name ?? "")\"?"),
                isPresented: Binding(get: { pendingDeleteBot != nil }, set: { if !$0 { pendingDeleteBot = nil } }),
                presenting: pendingDeleteBot
            ) { target in
                Button(L("仅删除记录", "Remove Bot Only"), role: .destructive) {
                    state.deleteBot(target, purgeData: false, on: connection)
                    if let ref { onDeleted(ref) }
                    pendingDeleteBot = nil
                }
                Button(L("删除并清理目录和记忆", "Delete with Workspace & Memory"), role: .destructive) {
                    state.deleteBot(target, purgeData: true, on: connection)
                    if let ref { onDeleted(ref) }
                    pendingDeleteBot = nil
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingDeleteBot = nil }
            } message: { _ in
                Text(L("可仅移除 Bot，或一并永久删除其文件与记忆。", "Remove only the Bot, or permanently delete its files and memory too."))
            }
    }
}
