import Foundation
import LuluBotCore

/// macOS 主窗口主区目的地（后续制品页等入口直接追加枚举分支，不叠加新布尔值）
public enum MainDestination: Hashable, Sendable {
    /// 当前选中的会话（无有效选中时由主窗口回退到排序后的第一项）
    case conversation
    /// 项目主页
    case projectHome(ProjectHomeRef)
    /// 制品页（跨服务器制品网格）
    case artifacts
}

public extension MainDestination {
    /// 目的地为项目主页时返回项目引用，否则为 nil
    var projectHome: ProjectHomeRef? {
        if case .projectHome(let home) = self { return home }
        return nil
    }
}

/// 主窗口主区导航状态机：统一维护目的地与对话所属项目上下文（纯逻辑，供 Mac AppState 持有）
public struct MainNavigationState: Equatable, Sendable {
    /// 主区当前目的地
    public private(set) var destination: MainDestination = .conversation
    /// 当前对话所属的项目上下文（进入同项目话题时保留，用于返回项目主页）
    public private(set) var projectContext: ProjectHomeRef?

    public init() {}

    /// 目的地为项目主页时的项目引用（仅看目的地，不校验项目是否存在）
    public var projectHome: ProjectHomeRef? {
        destination.projectHome
    }

    /// 当前生效的项目上下文：项目主页目的地优先，其次为对话保留的返回上下文
    public var projectHomeOrContext: ProjectHomeRef? {
        projectHome ?? projectContext
    }

    /// 选中会话：同项目保留返回上下文，其余情况清空，并进入对话目的地
    public mutating func selectConversation(serverId: String, conversationId: String, projectId: String?) {
        let home = projectHomeOrContext
        let sameProject = projectId != nil && home?.serverId == serverId && home?.projectId == projectId
        projectContext = sameProject ? home : nil
        destination = .conversation
    }

    /// 进入项目主页（调用方负责确认项目存在）
    public mutating func openProjectHome(_ ref: ProjectHomeRef) {
        destination = .projectHome(ref)
        projectContext = nil
    }

    /// 进入制品页（一级入口，不携带 Bot 过滤参数）
    public mutating func openArtifacts() {
        destination = .artifacts
        projectContext = nil
    }

    /// 按生效目的地解析选中会话引用：非对话目的地返回 nil（不回退首会话），对话目的地优先当前选中，失效时回退首项
    public func resolveConversationRef<Ref>(
        selected: Ref?,
        effectiveDestination: MainDestination? = nil,
        isAvailable: (Ref) -> Bool,
        fallback: () -> Ref?
    ) -> Ref? {
        guard (effectiveDestination ?? destination) == .conversation else { return nil }
        if let selected, isAvailable(selected) { return selected }
        return fallback()
    }

    /// 自动顺延选中会话时退出项目主页，但保留项目返回上下文（与旧版保留 selectedProjectHome 一致）
    public mutating func fallbackConversation() {
        if let home = projectHome { projectContext = home }
        destination = .conversation
    }

    /// 项目不再存在时清理目的地或返回上下文（目的地与上下文分别按各自项目校验）
    public mutating func removeMissingProject(serverId: String, exists: (String) -> Bool) {
        if let home = destination.projectHome, home.serverId == serverId, !exists(home.projectId) {
            destination = .conversation
        }
        if let context = projectContext, context.serverId == serverId, !exists(context.projectId) {
            projectContext = nil
        }
    }

    /// 清理不再存在的项目：目的地或返回上下文命中时退回对话
    public mutating func removeProject(serverId: String, projectId: String? = nil) {
        if let home = destination.projectHome, home.serverId == serverId,
           projectId == nil || home.projectId == projectId {
            destination = .conversation
        }
        if let context = projectContext, context.serverId == serverId,
           projectId == nil || context.projectId == projectId {
            projectContext = nil
        }
    }

    /// 移除服务器：清理该服务器上的项目目的地与返回上下文
    public mutating func removeServer(_ serverId: String) {
        removeProject(serverId: serverId)
    }
}
