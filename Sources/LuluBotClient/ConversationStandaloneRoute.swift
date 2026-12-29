import Foundation
import LuluBotCore

/// 会话独立窗口打开目标：项目会话一律打开项目独立两栏窗口并选中该会话，私聊会话打开 Bot 独立窗口
public enum ConversationStandaloneRoute: Equatable, Sendable {
    /// 私聊会话：无侧栏的 Bot 独立聊天窗口
    case conversationWindow(ConversationRef)
    /// 项目会话：项目独立两栏窗口（绑定所属项目并选中该会话）
    case projectWindow(ProjectHomeRef, conversation: ConversationRef)

    /// 按会话所属项目推导独立窗口目标
    public static func resolve(ref: ConversationRef, projectId: String?) -> Self {
        guard let projectId, !projectId.isEmpty else { return .conversationWindow(ref) }
        return .projectWindow(ProjectHomeRef(serverId: ref.serverId, projectId: projectId), conversation: ref)
    }
}

/// 按「默认打开窗口」偏好与独立窗口可见态推导出的统一打开目的地（系统通知、菜单栏与深链共用）
public enum ConversationOpenDestination: Equatable, Sendable {
    /// 主窗口选中私聊会话
    case mainConversation(ConversationRef)
    /// 主窗口打开项目（可选选中该项目会话）
    case mainProject(ProjectHomeRef, conversation: ConversationRef?)
    /// 独立窗口打开私聊会话（Bot 独立聊天窗口）
    case standaloneConversation(ConversationRef)
    /// 独立窗口打开项目两栏窗口（可选选中该项目会话）
    case standaloneProject(ProjectHomeRef, conversation: ConversationRef?)

    /// 是否打开独立窗口
    public var isStandalone: Bool {
        switch self {
        case .standaloneConversation, .standaloneProject: return true
        case .mainConversation, .mainProject: return false
        }
    }
}

extension ConversationStandaloneRoute {
    /// 是否走独立窗口：偏好独立窗口，或偏好主窗口但对应独立窗口已可见（聚焦已有独立窗口）
    public static func shouldOpenStandalone(
        preference: NotificationOpenTarget,
        isStandaloneVisible: Bool
    ) -> Bool {
        preference == .standaloneWindow || isStandaloneVisible
    }

    /// 按偏好与独立窗口可见态决策会话打开目的地：私聊会话、项目会话分别映射主窗口 / 独立窗口
    public static func resolveConversation(
        ref: ConversationRef,
        projectId: String?,
        preference: NotificationOpenTarget,
        isStandaloneVisible: Bool
    ) -> ConversationOpenDestination {
        let opensStandalone = shouldOpenStandalone(preference: preference, isStandaloneVisible: isStandaloneVisible)
        switch resolve(ref: ref, projectId: projectId) {
        case .conversationWindow:
            return opensStandalone ? .standaloneConversation(ref) : .mainConversation(ref)
        case .projectWindow(let projectRef, let conversation):
            return opensStandalone
                ? .standaloneProject(projectRef, conversation: conversation)
                : .mainProject(projectRef, conversation: conversation)
        }
    }

    /// 按偏好与独立窗口可见态决策项目打开目的地
    public static func resolveProject(
        _ projectRef: ProjectHomeRef,
        conversationRef: ConversationRef? = nil,
        preference: NotificationOpenTarget,
        isStandaloneVisible: Bool
    ) -> ConversationOpenDestination {
        shouldOpenStandalone(preference: preference, isStandaloneVisible: isStandaloneVisible)
            ? .standaloneProject(projectRef, conversation: conversationRef)
            : .mainProject(projectRef, conversation: conversationRef)
    }
}
