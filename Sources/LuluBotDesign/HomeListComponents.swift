import LuluBotClient
import LuluBotCore
import SwiftUI

/// 排序与筛选共用菜单里的服务器选项描述（Mac 与 iOS 共用）
public struct ServerFilterMenuItem: Equatable, Sendable {
    public let id: String
    public let title: String
    public let symbolName: String

    public init(id: String, title: String, symbolName: String) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
    }
}

/// 项目与制品「更多」菜单的共享元信息与分段构建辅助（Mac 与 iOS 顶栏共用）
@MainActor
public enum ListMoreMenu {
    /// 「更多」按钮统一 SF Symbol
    public static let symbolName = "ellipsis"
    /// 「更多」按钮统一文案（无障碍标签与提示共用）
    public static var buttonTitle: String { L("更多", "More") }

    /// 构造「全部 + 各服务器」筛选菜单项列表（多服筛选按钮、搜索顶栏与更多菜单共用）
    public static func serverFilterElements(
        servers: [ServerFilterMenuItem],
        selectedServerId: String?,
        onSelectServer: @escaping @MainActor (String?) -> Void
    ) -> [MenuElement] {
        var items: [MenuElement] = [
            .action(
                title: L("全部", "All"),
                icon: .systemImage(ServerIcon.cloud.symbolName),
                isChecked: selectedServerId == nil
            ) {
                onSelectServer(nil)
            }
        ]
        for server in servers {
            items.append(.action(
                title: server.title,
                icon: .systemImage(server.symbolName),
                isChecked: selectedServerId == server.id
            ) {
                onSelectServer(server.id)
            })
        }
        return items
    }

    /// 构造独立的服务器筛选菜单（对话顶栏、搜索顶栏与 Mac 侧栏底栏共用）
    public static func serverFilterMenu(
        servers: [ServerFilterMenuItem],
        selectedServerId: String?,
        onSelectServer: @escaping @MainActor (String?) -> Void
    ) -> MenuModel {
        MenuModel(elements: serverFilterElements(
            servers: servers,
            selectedServerId: selectedServerId,
            onSelectServer: onSelectServer
        ))
    }

    /// 多服务器时构造「服务器」筛选分组；单服返回 nil
    static func serverFilterGroup(
        servers: [ServerFilterMenuItem],
        selectedServerId: String?,
        onSelectServer: @escaping @MainActor (String?) -> Void
    ) -> MenuElement? {
        guard servers.count >= 2 else { return nil }
        return .group(
            title: L("服务器", "Server"),
            serverFilterElements(servers: servers, selectedServerId: selectedServerId, onSelectServer: onSelectServer)
        )
    }
}

/// 对话行右键 / 长按菜单（Mac 侧栏与 iOS 对话列表共用）
@MainActor
public enum ConversationRowMenu {
    public static func model(
        bot: Bot,
        session: EngineSession,
        onNewThread: @escaping @MainActor () -> Void,
        onOpenWindow: (@MainActor () -> Void)? = nil,
        onDelete: @escaping @MainActor () -> Void
    ) -> MenuModel {
        let mirror = session.mirror
        let pinned = mirror.isPinned(bot.id)
        let createSection: [MenuElement] = [
            .action(title: L("新建会话", "New Session"), icon: .systemImage("plus.bubble"), handler: onNewThread),
        ]
        var stateSection: [MenuElement] = [
            .action(
                title: pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin"),
                icon: .systemImage(pinned ? "pin.slash" : "pin")
            ) {
                if let request = mirror.togglePin(bot.id) { session.perform(request) }
            },
        ]
        if mirror.unreadCount(forBot: bot) > 0 {
            stateSection.append(.action(title: L("标为已读", "Mark as Read"), icon: .systemImage("envelope.open")) {
                for thread in mirror.openThreads(for: bot.id) {
                    session.markRead(conversationId: thread.id)
                }
            })
        } else if !mirror.tasks(for: bot.id).isEmpty {
            stateSection.append(.action(title: L("标为未读", "Mark as Unread"), icon: .systemImage("envelope.badge")) {
                session.markUnread(conversationId: bot.id)
            })
        }
        let openSection: [MenuElement] = onOpenWindow.map { handler in
            [.action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus"), handler: handler)]
        } ?? []
        let deleteSection: [MenuElement] = bot.isLead ? [] : [
            .action(title: L("删除 Bot", "Delete Bot"), icon: .systemImage("trash"), role: .destructive, handler: onDelete),
        ]
        return MenuModel.sectioned([createSection, stateSection, openSection, deleteSection])
    }
}

/// 项目行右键 / 长按菜单（Mac 侧栏与 iOS 项目列表共用）
@MainActor
public enum ProjectRowMenu {
    public static func model(
        project: Project,
        session: EngineSession,
        onNewThread: @escaping @MainActor (Bot) -> Void,
        onShowInfo: @escaping @MainActor () -> Void,
        onOpenWindow: (@MainActor () -> Void)? = nil
    ) -> MenuModel {
        var createSection: [MenuElement] = []
        if project.status == .active {
            let members = session.mirror.members(of: project.id)
            if let bot = ProjectNewThreadMenu.directBot(for: members) {
                createSection.append(.action(title: L("新建会话", "New Session"), icon: .systemImage("plus.bubble")) {
                    onNewThread(bot)
                })
            } else {
                createSection.append(.submenu(
                    title: L("新建会话", "New Session"),
                    icon: .systemImage("plus.bubble"),
                    elements: ProjectNewThreadMenu.elements(members: members, onSelect: onNewThread)
                ))
            }
        }
        let infoSection: [MenuElement] = [
            .action(title: L("项目信息", "Project Info"), icon: .systemImage("info.circle"), handler: onShowInfo),
        ]
        let openSection: [MenuElement] = onOpenWindow.map { handler in
            [.action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus"), handler: handler)]
        } ?? []
        return MenuModel.sectioned([createSection, infoSection, openSection], remoteFiles: session.remoteFiles)
    }
}

/// 首页对话 / 项目列表空态描述（Mac 侧栏与 iOS 首页共用统一图标与文案口径）
public enum HomeListEmptyState: Equatable, Sendable {
    case filteredChats
    case emptyChats
    case filteredProjects
    case emptyProjects

    public var symbolName: String {
        switch self {
        case .filteredChats, .filteredProjects: "line.3.horizontal.decrease.circle"
        case .emptyChats: "person.crop.circle.badge.plus"
        case .emptyProjects: "folder.badge.plus"
        }
    }

    public var title: String {
        switch self {
        case .filteredChats: L("暂无对话", "No Chats")
        case .emptyChats: L("还没有 Bot", "No Bots Yet")
        case .filteredProjects: L("暂无项目", "No Projects")
        case .emptyProjects: L("还没有项目", "No Projects Yet")
        }
    }

    public var description: String {
        switch self {
        case .filteredChats, .filteredProjects:
            L("切换筛选查看其他服务端", "Switch filter to view other servers")
        case .emptyChats:
            #if os(iOS)
            L("点右上角 + 新建一个 Bot", "Tap + at the top to create a Bot")
            #else
            L("点右上角 + 新建一个 Bot", "Click + at the top to create a Bot")
            #endif
        case .emptyProjects:
            #if os(iOS)
            L("点右上角 + 新建一个项目", "Tap + at the top to create a project")
            #else
            L("点右上角 + 新建一个项目", "Click + at the top to create a project")
            #endif
        }
    }
}
