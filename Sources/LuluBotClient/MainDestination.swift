import Foundation
import LuluBotCore

/// macOS 主窗口主区目的地（后续制品页等入口直接追加枚举分支，不叠加新布尔值）
public enum MainDestination: Hashable, Sendable {
    /// 当前展示的会话（对话入口的最近会话或项目内会话；无有效选中时由主窗口回退到排序后的第一项）
    case conversation
    /// 制品页（跨服务器制品网格）
    case artifacts
    /// 项目入口空态（没有任何活跃项目，或选中项目暂无会话时显示原生空状态，绝不回退到聊天页）
    case projectsEmpty
}

/// 主窗口一级入口：对话 / 项目 / 制品
public enum MainSection: String, CaseIterable, Hashable, Sendable {
    case chats
    case projects
    case artifacts
}

/// 项目入口记忆位点：未打开项目 / 选定了项目但暂无会话 / 项目内会话（绑定所属项目，结构性保证项目上下文不丢失）
public enum ProjectsLocation: Equatable, Hashable, Sendable {
    /// 尚未进入任何项目
    case empty
    /// 选定了项目但当前无选中会话（侧栏展开该项目，主区显示项目空态）
    case project(ProjectHomeRef)
    /// 停留在项目内会话，并记住所属项目
    case conversation(ConversationRef, project: ProjectHomeRef)

    /// 项目入口当前所属项目（项目空态或项目内会话）
    public var project: ProjectHomeRef? {
        switch self {
        case .empty: return nil
        case .project(let home), .conversation(_, let home): return home
        }
    }

    /// 项目内会话引用
    public var conversationRef: ConversationRef? {
        switch self {
        case .conversation(let ref, _): return ref
        case .empty, .project: return nil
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
            case .conversation:
                return .conversation
            case .project, .empty:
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

    /// 当前生效的项目上下文（项目空态或项目内会话所属项目；供侧栏展开高亮与新建项目会话使用）
    public var activeProjectHome: ProjectHomeRef? {
        guard section == .projects else { return nil }
        return projectsLocation.project
    }

    /// 切换到一级入口：各自记忆位点保持不变
    public mutating func selectSection(_ section: MainSection) {
        self.section = section
    }

    /// 选中会话：项目内会话进入项目入口并绑定所属项目；私聊进入对话入口并更新最近会话记忆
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

    /// 选定项目但暂无选中会话（调用方负责确认项目存在并展开侧栏）
    public mutating func openProject(_ ref: ProjectHomeRef) {
        section = .projects
        projectsLocation = .project(ref)
    }

    /// 进入项目内会话并绑定所属项目
    public mutating func openProjectConversation(_ ref: ConversationRef, project: ProjectHomeRef) {
        section = .projects
        projectsLocation = .conversation(ref, project: project)
    }

    /// 进入制品页（一级入口，不携带 Bot 过滤参数）；对话与项目记忆位点保持不变
    public mutating func openArtifacts() {
        section = .artifacts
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
        // 项目入口下的项目会话失效绝不回退到私聊列表，由项目位点退回项目空态或顺延同项目会话
        return section == .chats ? fallback() : nil
    }

    /// 项目内会话失效时顺延到同项目下一条开放会话（`next`）；无下一条时停留在项目空态，绝不回退到私聊列表
    public mutating func fallbackProjectConversation(to next: ConversationRef? = nil) {
        guard case .conversation(_, let project) = projectsLocation else { return }
        projectsLocation = next.map { .conversation($0, project: project) } ?? .project(project)
    }

    /// 当前对话失效时顺延：对话入口落到给定首项；项目内会话退回项目空态（保留项目上下文）
    public mutating func fallbackConversation(to first: ConversationRef? = nil) {
        switch section {
        case .chats:
            if let first { lastChatRef = first }
        case .projects:
            fallbackProjectConversation()
        case .artifacts:
            break
        }
    }

    /// 项目不再存在时清理项目位点（项目空态与项目内会话按所属项目分别校验）
    public mutating func removeMissingProject(serverId: String, exists: (String) -> Bool) {
        if let project = projectsLocation.project, project.serverId == serverId, !exists(project.projectId) {
            projectsLocation = .empty
        }
    }

    /// 清理不再存在的项目：命中项目空态或项目内会话所属项目时清空项目位点
    public mutating func removeProject(serverId: String, projectId: String? = nil) {
        guard let project = projectsLocation.project else { return }
        if project.serverId == serverId && (projectId == nil || project.projectId == projectId) {
            projectsLocation = .empty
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
