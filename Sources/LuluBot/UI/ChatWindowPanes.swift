import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 聊天窗口的外部动作（由 AppDelegate 注入，主窗口与独立窗口各取所需）
struct ChatWindowActions {
    var onDismiss: () -> Void
    /// 主窗口：在独立窗口中打开会话
    var onOpenWindow: ((ConversationRef) -> Void)? = nil
    /// 独立窗口：回到主窗口打开会话
    var onFocusInMainWindow: ((ConversationRef) -> Void)? = nil
    var onBotDeleted: (ConversationRef) -> Void
    var onOpenSettings: () -> Void = {}
    /// 主窗口：直达设置 › 服务端
    var onOpenServerSettings: (() -> Void)? = nil
    var onShowPermissions: () -> Void
    /// 独立窗口：置顶开关
    var onTogglePin: (() -> Void)? = nil
}

/// 主窗口与独立窗口的差异：当前会话与各快捷键触发计数从哪里取
@MainActor
struct ChatWindowContext {
    let state: AppState
    /// 独立窗口固定的跨服会话引用；nil 表示主窗口（跟随侧栏选中）
    let standaloneRef: ConversationRef?

    var isStandalone: Bool { standaloneRef != nil }
    /// 当前窗口的跨服会话引用（主窗口停留在项目主页时为 nil）
    var ref: ConversationRef? {
        if let standaloneRef { return standaloneRef }
        return state.selectedConversationRef
    }
    /// 主窗口当前项目主页上下文（独立窗口没有项目主页）
    var projectHomeRef: ProjectHomeRef? {
        guard !isStandalone else { return nil }
        return state.mainProjectHome
    }
    /// 主窗口项目主页所属连接
    var projectHomeConnection: MacConnection? {
        guard let home = projectHomeRef else { return nil }
        return state.pool.connection(for: home.serverId)
    }
    /// 当前窗口所属服务器连接
    var connection: MacConnection? { state.connection(for: ref) }
    /// 当前窗口所属连接的远程文件管理器
    var remoteFiles: RemoteFiles { connection?.session.remoteFiles ?? state.fallbackRemoteFiles }
    var target: ChatTarget? {
        guard let ref, let mirror = connection?.session.mirror else { return nil }
        return mirror.target(for: ref.conversationId)
    }
    /// 主窗口项目话题聊天页是否显示返回项目主页的 ‹ 按钮
    var showsBackToProjectHome: Bool {
        !isStandalone && target?.thread.projectId != nil
    }
    private var standaloneKey: String? { standaloneRef?.compositeKey }
    var isPinned: Bool {
        guard let key = standaloneKey else { return false }
        return state.pinnedConversationKeys.contains(key)
    }
    var moreMenuToggle: Int {
        guard let key = standaloneKey else { return state.moreMenuToggleRevision }
        return state.moreMenuToggleByBot[key] ?? 0
    }
    var addMenuToggle: Int {
        guard let key = standaloneKey else { return state.addMenuToggleRevision }
        return state.addMenuToggleByBot[key] ?? 0
    }
    var shortcutsToggle: Int {
        guard let key = standaloneKey else { return state.shortcutsToggleRevision }
        return state.shortcutsToggleByBot[key] ?? 0
    }
    var botInfoToggle: Int { standaloneRef == nil ? state.botInfoToggleRevision : 0 }
}
