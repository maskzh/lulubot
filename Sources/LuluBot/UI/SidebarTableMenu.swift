import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign

/// 侧栏表格统一右键菜单宿主：挂载在 `tableView.menu`，按 `clickedRow` 动态重建菜单项
@MainActor
final class SidebarTableMenu: NSObject, NSMenuDelegate {
    /// 表格共享的唯一菜单实例
    let menu = NSMenu(title: "")
    /// 当前表格行序列（由表格控制器同步）
    var rows: [SidebarRow] = []
    /// 当前右键命中的行索引（生产环境读取 `tableView.clickedRow`，测试可注入）
    var clickedRowProvider: () -> Int = { -1 }
    /// 按行构建菜单模型（返回 nil 表示该行无菜单）
    var modelProvider: (SidebarRow) -> MenuModel? = { _ in nil }
    /// 右键菜单展开 / 收起时通知表格更新圆角高亮框所在行（-1 表示隐藏）
    var onHighlightRowChange: ((Int) -> Void)?

    override init() {
        super.init()
        menu.delegate = self
    }

    /// 菜单展开前按当前命中行重建菜单项
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = clickedRowProvider()
        guard rows.indices.contains(row), let model = modelProvider(rows[row]) else { return }
        NativeMenuBuilder.populate(model, into: menu)
    }

    /// 菜单展开时点亮命中行圆角外框（对齐访达 / 备忘录原生右键反馈）
    func menuWillOpen(_: NSMenu) {
        let row = clickedRowProvider()
        onHighlightRowChange?(rows.indices.contains(row) ? row : -1)
    }

    /// 菜单关闭后立即撤掉高亮外框
    func menuDidClose(_: NSMenu) {
        onHighlightRowChange?(-1)
    }
}

/// 侧栏表格各行的菜单模型构建（复用现有 `MenuModel` 与 `ProjectThreadRowMenu`）
@MainActor
enum SidebarRowMenuBuilder {
    /// 按行生成菜单模型；搜索行与无对应数据的行不提供右键菜单
    static func model(
        for row: SidebarRow,
        state: AppState,
        dialogs: SidebarDialogsModel,
        isProjectWindow: Bool = false,
        onOpenWindow: @escaping (ConversationRef) -> Void,
        onRequestDelete: @escaping (Bot, ConversationRef, MacConnection) -> Void,
        onOpenProjectWindow: @escaping (ProjectHomeRef, ConversationRef?) -> Void,
        onFocusProjectInMainWindow: ((ProjectHomeRef, ConversationRef?) -> Void)? = nil
    ) -> MenuModel? {
        switch row {
        case .conversation(let ref):
            return conversationMenu(
                ref: ref,
                state: state,
                onOpenWindow: onOpenWindow,
                onRequestDelete: onRequestDelete
            )
        case .project(let home), .archivedProject(let home):
            return projectMenu(
                home: home,
                state: state,
                dialogs: dialogs,
                onOpenProjectWindow: { onOpenProjectWindow($0, nil) }
            )
        case .projectThread(let home, let threadId):
            return threadMenu(
                home: home,
                threadId: threadId,
                state: state,
                dialogs: dialogs,
                isProjectWindow: isProjectWindow,
                onOpenProjectWindow: onOpenProjectWindow,
                onFocusProjectInMainWindow: onFocusProjectInMainWindow
            )
        default:
            return nil
        }
    }

    /// 对话行右键菜单：新建会话 │ 置顶 / 已读未读 │ 在新窗口中打开 │ 删除 Bot
    private static func conversationMenu(
        ref: ConversationRef,
        state: AppState,
        onOpenWindow: @escaping (ConversationRef) -> Void,
        onRequestDelete: @escaping (Bot, ConversationRef, MacConnection) -> Void
    ) -> MenuModel? {
        guard let connection = state.pool.connection(for: ref.serverId),
              let target = connection.session.mirror.target(for: ref.conversationId) else { return nil }
        let bot = target.bot
        let mirror = connection.session.mirror
        let pinned = mirror.isPinned(bot.id)
        // 私聊入口只承接同 Bot 的私聊会话，不把项目会话带入新会话
        let currentThreadId: String? = if let selected = state.selectedConversationRef,
                                         selected.serverId == connection.id,
                                         let selectedTarget = mirror.target(for: selected.conversationId),
                                         selectedTarget.bot.id == bot.id,
                                         selectedTarget.thread.projectId == nil {
            selected.conversationId
        } else {
            nil
        }
        let createSection: [MenuElement] = [
            .action(title: L("新建会话", "New Session"), icon: .systemImage("plus.bubble")) {
                state.startNewThread(for: bot, from: currentThreadId ?? bot.id, on: connection)
            },
        ]
        var stateSection: [MenuElement] = [
            .action(title: pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin"), icon: .systemImage(pinned ? "pin.slash" : "pin")) {
                if let request = mirror.togglePin(bot.id) {
                    connection.session.perform(request)
                }
            },
        ]
        if mirror.unreadCount(forBot: bot) > 0 {
            stateSection.append(.action(title: L("标为已读", "Mark as Read"), icon: .systemImage("envelope.open")) {
                for thread in mirror.openThreads(for: bot.id) {
                    connection.session.markRead(conversationId: thread.id)
                }
            })
        } else if !mirror.tasks(for: bot.id).isEmpty {
            stateSection.append(.action(title: L("标为未读", "Mark as Unread"), icon: .systemImage("envelope.badge")) {
                connection.session.markUnread(conversationId: bot.id)
            })
        }
        let openSection: [MenuElement] = [
            .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                onOpenWindow(ref)
            },
        ]
        var destructiveSection: [MenuElement] = []
        if !bot.isLead {
            destructiveSection.append(.action(title: L("删除 Bot", "Delete Bot"), icon: .systemImage("trash"), role: .destructive) {
                onRequestDelete(bot, ref, connection)
            })
        }
        return MenuModel.sectioned([createSection, stateSection, openSection, destructiveSection])
    }

    /// 项目父行右键菜单：新建会话（活跃） │ 项目信息 │ 在新窗口中打开
    private static func projectMenu(
        home: ProjectHomeRef,
        state: AppState,
        dialogs: SidebarDialogsModel,
        onOpenProjectWindow: @escaping (ProjectHomeRef) -> Void
    ) -> MenuModel? {
        guard let connection = state.pool.connection(for: home.serverId),
              let project = connection.session.mirror.project(id: home.projectId) else { return nil }
        let mirror = connection.session.mirror
        var createSection: [MenuElement] = []
        if project.status == .active {
            let members = mirror.members(of: project.id)
            let openDraft: @MainActor (Bot) -> Void = { bot in
                state.expandProject(home)
                state.startProjectDraft(projectId: project.id, botId: bot.id, on: connection)
            }
            if let bot = ProjectNewThreadMenu.directBot(for: members) {
                createSection.append(.action(title: L("新建会话", "New Session"), icon: .systemImage("plus.bubble")) {
                    openDraft(bot)
                })
            } else {
                createSection.append(.submenu(
                    title: L("新建会话", "New Session"),
                    icon: .systemImage("plus.bubble"),
                    elements: ProjectNewThreadMenu.elements(members: members) { bot in
                        openDraft(bot)
                    }
                ))
            }
        }
        let infoSection: [MenuElement] = [
            .action(title: L("项目信息", "Project Info"), icon: .systemImage("info.circle")) {
                dialogs.projectInfoHome = home
            },
        ]
        let openSection: [MenuElement] = [
            .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                onOpenProjectWindow(home)
            },
        ]
        return MenuModel.sectioned(
            [createSection, infoSection, openSection],
            remoteFiles: connection.session.remoteFiles
        )
    }

    /// 项目会话子行右键菜单：重命名 │ 在新/主窗口中打开 · 终端入口 │ 完成
    private static func threadMenu(
        home: ProjectHomeRef,
        threadId: String,
        state: AppState,
        dialogs: SidebarDialogsModel,
        isProjectWindow: Bool,
        onOpenProjectWindow: @escaping (ProjectHomeRef, ConversationRef?) -> Void,
        onFocusProjectInMainWindow: ((ProjectHomeRef, ConversationRef?) -> Void)?
    ) -> MenuModel? {
        guard let connection = state.pool.connection(for: home.serverId),
              let project = connection.session.mirror.project(id: home.projectId),
              let row = connection.session.mirror.projectWindowRows(projectId: home.projectId).first(where: { $0.id == threadId }) else {
            return nil
        }
        let serverId = connection.id
        let threadRef = ConversationRef(serverId: serverId, conversationId: row.id)
        let windowAction: MenuElement?
        if isProjectWindow {
            if let onFocusProjectInMainWindow {
                windowAction = .action(title: L("在主窗口中打开", "Open in Main Window"), icon: .systemImage("macwindow")) {
                    onFocusProjectInMainWindow(home, threadRef)
                }
            } else {
                windowAction = nil
            }
        } else {
            windowAction = .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                onOpenProjectWindow(home, threadRef)
            }
        }
        return ProjectThreadRowMenu.model(
            row: row,
            isProjectActive: project.status == .active,
            connection: connection,
            state: state,
            windowAction: windowAction,
            onRename: { thread in
                dialogs.requestRename(thread, serverId: serverId)
            }
        )
    }
}
