import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 项目会话「完成」动作的统一资格与执行（聊天顶栏更多菜单、项目会话行菜单与 ⌥⌘D 快捷键共用）
@MainActor
enum ProjectThreadCompletion {
    /// 是否可完成：活跃项目内、非主会话、非本地草稿且仍为开放状态的会话
    static func canComplete(_ thread: BotThread, on connection: MacConnection?) -> Bool {
        guard let connection,
              let projectId = thread.projectId,
              connection.session.mirror.project(id: projectId)?.status == .active,
              !thread.isDefault,
              !thread.isDraft,
              thread.status == .open else { return false }
        return true
    }

    /// 标记完成（关闭会话）
    static func complete(_ thread: BotThread, on connection: MacConnection) {
        Task { @MainActor in _ = await connection.session.closeThread(threadId: thread.id) }
    }
}

/// 顶栏共用尺寸与按钮宽度
enum ChatTopBarMetrics {
    /// 顶栏总高度：上边距 + 胶囊高度（与 unified 标题栏同高）
    static var height: CGFloat { WindowLayout.edgeVerticalInset + WindowLayout.controlHeight }
    /// 顶栏右侧玻璃胶囊里置顶 / 更多按钮的统一宽度
    static let pillButtonWidth: CGFloat = 34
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
            .macSheet(isPresented: $isPresented, sizing: .form) { size in
                ShortcutsReferenceSheet(
                    quickEntryDisplay: state.quickEntryHotKey?.display ?? L("未设置", "Not Set"),
                    rexInstalled: state.isRexInstalled,
                    size: size,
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
                .foregroundStyle(DS.StatusColor.warning)
                .frame(width: WindowLayout.controlHeight, height: WindowLayout.controlHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(L("缺少系统权限", "Missing Permissions"))
        .help(L("缺少系统权限", "Missing Permissions"))
    }
}

/// 会话顶栏（对话面板）：无底色会话标题、Bot 信息、权限提示、置顶与 ⌘K 更多菜单
struct ConversationTopBar: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions

    @State private var isBotInfoPresented = false
    @State private var moreMenuAnchor = NativeMenuAnchorBox()
    @State private var pendingRenameThread: BotThread?
    @State private var renameThreadTitle = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let _ = state.clientPreferences.language
        return bar
            .modifier(ChatTopBarChrome(context: context))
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
            .onChange(of: context.renameThreadToggle) { _, _ in presentRenameIfAllowed() }
    }

    /// ⇧⌘R 重命名当前非主会话（与「更多」菜单重命名项共用同一弹窗与资格判断）
    private func presentRenameIfAllowed() {
        guard let target = context.target,
              let mirror = context.connection?.session.mirror,
              !target.thread.isDefault,
              mirror.canRenameThread(target.thread) else { return }
        renameThreadTitle = target.thread.title
        pendingRenameThread = target.thread
    }

    /// 无底色标题 + 两侧玻璃控件，三栏左右等宽侧槽保证短标题居中、长标题截断且不重叠
    private var bar: some View {
        // 三栏包进同一个玻璃容器合并采样：左右侧槽等宽，短标题居中、长标题吃满中间并自然截断
        GlassEffectContainer(spacing: DS.Spacing.xl) {
            HStack(spacing: DS.Spacing.xl) {
                // 左侧等宽占位槽：保证短标题居中、长标题在两侧槽之间截断，单聊与项目会话顶栏完全一致
                HStack(spacing: 0) {}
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
        .help(L("Bot 详情 (⌘I)", "Bot Details (⌘I)"))
        .macSheet(isPresented: $isBotInfoPresented, sizing: .form) { size in
            if let connection {
                BotInfoSheet(
                    botId: target.bot.id,
                    connection: connection,
                    state: state,
                    size: size,
                    onClose: { isBotInfoPresented = false },
                    onDeleted: {
                        if let ref = context.ref { actions.onBotDeleted(ref) }
                    }
                )
            }
        }
        .nativeContextActions { contextActions(for: target, connection: connection) }
    }

    /// 顶栏会话标题的右键菜单：新窗口、终端 / Rex 入口，以及私聊会话切换 / 新建 / 重命名 / 关闭
    private func contextActions(for target: ChatTarget, connection: MacConnection?) -> MenuModel {
        var elements: [MenuElement] = []
        if let onOpenWindow = actions.onOpenWindow, let ref = context.ref {
            elements.append(.action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                onOpenWindow(ref)
            })
        }
        if let projectWindow = context.projectWindowState,
           let onFocusProject = actions.onFocusProjectInMainWindow,
           let ref = context.ref {
            elements.append(.action(title: L("在主窗口中打开", "Open in Main Window"), icon: .systemImage("macwindow")) {
                onFocusProject(projectWindow.projectRef, ref)
            })
        } else if let onFocusInMainWindow = actions.onFocusInMainWindow, let ref = context.ref {
            elements.append(.action(title: L("在主窗口中打开", "Open in Main Window"), icon: .systemImage("macwindow")) {
                onFocusInMainWindow(ref)
            })
        }
        if let connection {
            let entry = state.sessionTerminalEntry(for: connection)
            elements.append(.action(title: entry.openTitle, icon: .systemImage(SessionTerminalEntry.symbolName)) {
                switch entry {
                case .rex: state.openInRex(for: target.thread, owner: target.bot, connection: connection)
                case .terminal: state.openAttachInTerminal(for: target.thread, owner: target.bot, connection: connection)
                }
            })
            let presentation = ThreadSwitcherPresentation(
                mirror: connection.session.mirror,
                bot: target.bot,
                threadId: target.thread.id
            )
            if presentation.allowsThreadSwitching {
                let switcher = ThreadSwitcherMenu.model(
                    items: presentation.items,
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
                if !switcher.isEmpty {
                    elements.append(.separator)
                    elements.append(contentsOf: switcher.elements)
                }
            }
        }
        return MenuModel(elements: elements)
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

                    sessionMoreButton()
                }
                .padding(.horizontal, DS.Spacing.xs)
                .frame(height: WindowLayout.controlHeight)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
        } else {
            // 主窗口只有「更多」单个按钮：标准正圆玻璃按钮，不再包成扁胶囊
            sessionMoreButton(
                width: WindowLayout.controlHeight,
                hitShape: AnyShape(Circle())
            )
            .glassEffect(.regular.interactive(), in: .circle)
        }
    }

    /// 顶栏右侧「更多」按钮（独立窗口与置顶按钮共享同一玻璃胶囊；主窗口为单独正圆）
    private func sessionMoreButton(
        width: CGFloat = ChatTopBarMetrics.pillButtonWidth,
        hitShape: AnyShape = AnyShape(Rectangle())
    ) -> some View {
        Button { presentMoreMenu() } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: width, height: WindowLayout.controlHeight)
                .contentShape(hitShape)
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

    /// 更多菜单（与侧栏右键菜单统一为四段式顺序）：
    /// 开启新话题 / 重命名 │ 在新或主窗口中打开 · 终端 / Rex 入口 │ 完成（活跃项目会话）
    private func moreMenuModel(for target: ChatTarget, ref: ConversationRef) -> MenuModel {
        let connection = context.connection
        return Self.buildMoreMenu(
            target: target,
            ref: ref,
            isStandalone: context.isStandalone,
            connection: connection,
            state: state,
            onOpenWindow: { actions.onOpenWindow?(ref) },
            onOpenMainWindow: {
                if let projectWindow = context.projectWindowState {
                    actions.onFocusProjectInMainWindow?(projectWindow.projectRef, ref)
                } else {
                    actions.onFocusInMainWindow?(ref)
                }
            },
            onRename: {
                renameThreadTitle = target.thread.title
                pendingRenameThread = target.thread
            }
        )
    }

    /// 构造聊天顶栏「更多」菜单（独立方法，便于单测直接校验顺序与分段）
    static func buildMoreMenu(
        target: ChatTarget,
        ref _: ConversationRef,
        isStandalone: Bool,
        connection: MacConnection?,
        state: AppState,
        onOpenWindow: @escaping @MainActor () -> Void,
        onOpenMainWindow: @escaping @MainActor () -> Void,
        onRename: @escaping @MainActor () -> Void
    ) -> MenuModel {
        let openModifiers: MenuKeyModifiers = [.command, .option]
        let bot = target.bot

        var primarySection: [MenuElement] = []
        if target.thread.isDefault {
            primarySection.append(.action(
                title: L("开启新话题", "New Topic"),
                icon: .systemImage("plus.bubble"),
                keyEquivalent: "n",
                keyEquivalentModifiers: openModifiers
            ) {
                state.resetBotContext(bot, on: connection)
            })
        } else if let connection, connection.session.mirror.canRenameThread(target.thread) {
            primarySection.append(.action(
                title: L("重命名", "Rename"),
                icon: .systemImage("pencil"),
                keyEquivalent: "r",
                keyEquivalentModifiers: [.command, .shift],
                handler: onRename
            ))
        }

        var openSection: [MenuElement] = []
        if isStandalone {
            openSection.append(.action(
                title: L("在主窗口中打开", "Open in Main Window"),
                icon: .systemImage("macwindow"),
                keyEquivalent: "o",
                keyEquivalentModifiers: openModifiers,
                handler: onOpenMainWindow
            ))
        } else {
            openSection.append(.action(
                title: L("在新窗口中打开", "Open in New Window"),
                icon: .systemImage("macwindow.badge.plus"),
                keyEquivalent: "o",
                keyEquivalentModifiers: openModifiers,
                handler: onOpenWindow
            ))
        }
        let entry = state.sessionTerminalEntry(for: connection)
        openSection.append(.action(
            title: entry.openTitle,
            icon: .systemImage(SessionTerminalEntry.symbolName),
            keyEquivalent: "t",
            keyEquivalentModifiers: openModifiers
        ) {
            switch entry {
            case .rex: state.openInRex(for: target.thread, owner: bot, connection: connection)
            case .terminal: state.openAttachInTerminal(for: target.thread, owner: bot, connection: connection)
            }
        })

        var finishSection: [MenuElement] = []
        if ProjectThreadCompletion.canComplete(target.thread, on: connection), let connection {
            finishSection.append(.action(
                title: L("完成", "Complete"),
                icon: .systemImage("checkmark"),
                keyEquivalent: "d",
                keyEquivalentModifiers: [.command, .option]
            ) {
                ProjectThreadCompletion.complete(target.thread, on: connection)
            })
        }

        return MenuModel.sectioned([primarySection, openSection, finishSection])
    }
}
