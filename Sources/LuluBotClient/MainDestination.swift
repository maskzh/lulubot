import Foundation
import LuluBotCore

/// macOS 主窗口主区目的地（后续制品页等入口直接追加枚举分支，不叠加新布尔值）
public enum MainDestination: Hashable, Sendable {
    /// 当前展示的会话（对话入口的最近会话或项目内会话；无有效选中时由主窗口回退到排序后的第一项）
    case conversation
    /// 项目主页
    case projectHome(ProjectHomeRef)
    /// 制品页（跨服务器制品网格）
    case artifacts
    /// 项目入口空态（没有任何活跃项目时显示原生空状态，绝不回退到聊天页）
    case projectsEmpty
}

public extension MainDestination {
    /// 目的地为项目主页时返回项目引用，否则为 nil
    var projectHome: ProjectHomeRef? {
        if case .projectHome(let home) = self { return home }
        return nil
    }
}

/// 主窗口一级入口：对话 / 项目 / 制品
public enum MainSection: String, CaseIterable, Hashable, Sendable {
    case chats
    case projects
    case artifacts
}

/// 项目入口记忆位点：未打开项目 / 项目主页 / 项目内会话（绑定所属项目主页，结构性保证可返回）
public enum ProjectsLocation: Equatable, Hashable, Sendable {
    /// 尚未进入任何项目
    case empty
    /// 停留在项目主页
    case home(ProjectHomeRef)
    /// 停留在项目内会话，并记住所属项目主页
    case conversation(ConversationRef, project: ProjectHomeRef)

    /// 项目内会话所属项目主页
    public var projectHome: ProjectHomeRef? {
        switch self {
        case .empty, .home: return nil
        case .conversation(_, let project): return project
        }
    }

    /// 项目内会话引用
    public var conversationRef: ConversationRef? {
        switch self {
        case .conversation(let ref, _): return ref
        case .empty, .home: return nil
        }
    }
}

/// 主窗口主区导航状态机：当前入口 + 三入口各自记忆位点（纯逻辑，供 Mac AppState 持有，不下沉给 iOS）
public struct MainNavigationState: Equatable, Sendable {
    /// 当前一级入口
    public private(set) var section: MainSection
    /// 对话入口记忆位点：最近停留的对话
    public private(set) var lastChatRef: ConversationRef?
    /// 项目入口记忆位点
    public private(set) var projectsLocation: ProjectsLocation

    public init(
        section: MainSection = .chats,
        lastChatRef: ConversationRef? = nil,
        projectsLocation: ProjectsLocation = .empty
    ) {
        self.section = section
        self.lastChatRef = lastChatRef
        self.projectsLocation = projectsLocation
    }

    /// 由当前入口与项目位点派生的主区目的地
    public var destination: MainDestination {
        switch section {
        case .chats:
            return .conversation
        case .artifacts:
            return .artifacts
        case .projects:
            switch projectsLocation {
            case .home(let home):
                return .projectHome(home)
            case .conversation:
                return .conversation
            case .empty:
                return .projectsEmpty
            }
        }
    }

    /// 当前主区展示的会话引用（对话入口的最近会话，或项目内会话）
    public var activeConversationRef: ConversationRef? {
        switch section {
        case .chats:
            return lastChatRef
        case .projects:
            return projectsLocation.conversationRef
        case .artifacts:
            return nil
        }
    }

    /// 当前生效的项目上下文（项目主页或项目内会话所属主页；供顶栏、侧栏高亮与新建项目会话使用）
    public var activeProjectHome: ProjectHomeRef? {
        guard section == .projects else { return nil }
        switch projectsLocation {
        case .home(let home), .conversation(_, let home):
            return home
        case .empty:
            return nil
        }
    }

    /// 目的地为项目主页时的项目引用（仅看目的地，不校验项目是否存在）
    public var projectHome: ProjectHomeRef? {
        destination.projectHome
    }

    /// 切换到一级入口：各自记忆位点保持不变
    public mutating func selectSection(_ section: MainSection) {
        self.section = section
    }

    /// 选中会话：项目内会话进入项目入口并绑定所属项目主页；私聊进入对话入口并更新最近会话记忆
    public mutating func selectConversation(_ ref: ConversationRef, projectId: String?) {
        if let projectId {
            let home = ProjectHomeRef(serverId: ref.serverId, projectId: projectId)
            section = .projects
            projectsLocation = .conversation(ref, project: home)
        } else {
            section = .chats
            lastChatRef = ref
        }
    }

    /// 进入项目主页（调用方负责确认项目存在）
    public mutating func openProjectHome(_ ref: ProjectHomeRef) {
        section = .projects
        projectsLocation = .home(ref)
    }

    /// 进入项目内会话并绑定所属项目主页
    public mutating func openProjectConversation(_ ref: ConversationRef, project: ProjectHomeRef) {
        section = .projects
        projectsLocation = .conversation(ref, project: project)
    }

    /// 进入制品页（一级入口，不携带 Bot 过滤参数）；对话与项目记忆位点保持不变
    public mutating func openArtifacts() {
        section = .artifacts
    }

    /// 从项目内会话返回所属项目主页
    public mutating func backToProjectHome() {
        guard case .conversation(_, let project) = projectsLocation else { return }
        section = .projects
        projectsLocation = .home(project)
    }

    /// 按生效目的地解析选中会话引用：非对话目的地返回 nil（不回退首会话），对话目的地优先当前选中，失效时仅在对话入口回退首项
    public func resolveConversationRef<Ref>(
        selected: Ref?,
        effectiveDestination: MainDestination? = nil,
        isAvailable: (Ref) -> Bool,
        fallback: () -> Ref?
    ) -> Ref? {
        guard (effectiveDestination ?? destination) == .conversation else { return nil }
        if let selected, isAvailable(selected) { return selected }
        // 项目入口下的项目会话失效绝不回退到私聊列表，由项目位点退回所属项目主页
        return section == .chats ? fallback() : nil
    }

    /// 项目内会话已不可用时退回所属项目主页（仍在项目入口；无项目会话或会话可用时不变）
    public mutating func fallbackUnavailableProjectConversation(isAvailable: (ConversationRef) -> Bool) {
        guard case .conversation(let ref, _) = projectsLocation, !isAvailable(ref) else { return }
        backToProjectHome()
    }

    /// 当前对话失效时顺延：对话入口落到给定首项；项目内会话退回所属项目主页（保留项目上下文）
    public mutating func fallbackConversation(to first: ConversationRef? = nil) {
        switch section {
        case .chats:
            if let first { lastChatRef = first }
        case .projects:
            if case .conversation(_, let project) = projectsLocation {
                projectsLocation = .home(project)
            }
        case .artifacts:
            break
        }
    }

    /// 项目不再存在时清理项目位点（项目主页与项目内会话按所属项目分别校验）
    public mutating func removeMissingProject(serverId: String, exists: (String) -> Bool) {
        switch projectsLocation {
        case .home(let home) where home.serverId == serverId && !exists(home.projectId):
            projectsLocation = .empty
        case .conversation(_, let home) where home.serverId == serverId && !exists(home.projectId):
            projectsLocation = .empty
        default:
            break
        }
    }

    /// 清理不再存在的项目：命中项目主页或项目内会话所属项目时清空项目位点
    public mutating func removeProject(serverId: String, projectId: String? = nil) {
        let matches: (ProjectHomeRef) -> Bool = { home in
            home.serverId == serverId && (projectId == nil || home.projectId == projectId)
        }
        switch projectsLocation {
        case .home(let home) where matches(home):
            projectsLocation = .empty
        case .conversation(_, let home) where matches(home):
            projectsLocation = .empty
        default:
            break
        }
    }

    /// 移除服务器：清理该服务器上的对话记忆、项目位点与项目内会话
    public mutating func removeServer(_ serverId: String) {
        removeProject(serverId: serverId)
        if lastChatRef?.serverId == serverId {
            lastChatRef = nil
        }
    }
}
