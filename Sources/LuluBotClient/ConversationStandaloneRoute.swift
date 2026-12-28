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
