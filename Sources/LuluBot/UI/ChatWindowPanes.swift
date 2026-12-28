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
    /// 主窗口：在独立窗口中打开项目（可带初始会话）
    var onOpenProjectWindow: ((ProjectHomeRef, ConversationRef?) -> Void)? = nil
    /// Bot 独立窗口：回到主窗口打开会话
    var onFocusInMainWindow: ((ConversationRef) -> Void)? = nil
    /// 项目独立窗口：回到主窗口聚焦项目 / 当前会话
    var onFocusProjectInMainWindow: ((ProjectHomeRef, ConversationRef?) -> Void)? = nil
    var onBotDeleted: (ConversationRef) -> Void
    var onOpenSettings: () -> Void = {}
    /// 主窗口：直达设置 › 服务端
    var onOpenServerSettings: (() -> Void)? = nil
    var onShowPermissions: () -> Void
    /// 独立窗口：置顶开关
    var onTogglePin: (() -> Void)? = nil
}

/// 聊天窗口模式：主窗口跟随侧栏选中 / Bot 独立窗口固定会话 / 项目独立窗口跟随项目窗口选中
@MainActor
enum ChatWindowMode {
    case main
    case standaloneBot(ConversationRef)
    case standaloneProject(ProjectWindowState)
}

/// 主窗口与独立窗口的差异：当前会话、窗口隔离键与各快捷键触发计数从哪里取
@MainActor
struct ChatWindowContext {
    let state: AppState
    let mode: ChatWindowMode

    init(state: AppState, mode: ChatWindowMode) {
        self.state = state
        self.mode = mode
    }

    /// 是否独立窗口（Bot 独立窗口 / 项目独立窗口）
    var isStandalone: Bool {
        if case .main = mode { return false }
        return true
    }

    /// 是否主窗口
    var isMain: Bool {
        if case .main = mode { return true }
        return false
    }

    /// 项目独立窗口状态（主窗口与 Bot 独立窗口为 nil）
    var projectWindowState: ProjectWindowState? {
        if case .standaloneProject(let windowState) = mode { return windowState }
        return nil
    }

    /// Bot 独立窗口固定的跨服会话引用
    var standaloneConversationRef: ConversationRef? {
        if case .standaloneBot(let ref) = mode { return ref }
        return nil
    }

    /// 当前窗口的跨服会话引用（主窗口停留在项目主页时为 nil）
    var ref: ConversationRef? {
        switch mode {
        case .main: return state.selectedConversationRef
        case .standaloneBot(let ref): return ref
        case .standaloneProject(let windowState): return windowState.selectedConversationRef
        }
    }

    /// 主窗口当前项目主页上下文（独立窗口没有项目主页顶栏）
    var projectHomeRef: ProjectHomeRef? {
        guard isMain else { return nil }
        return state.mainProjectHome
    }

    /// 主窗口项目主页所属连接
    var projectHomeConnection: MacConnection? {
        guard let home = projectHomeRef else { return nil }
        return state.pool.connection(for: home.serverId)
    }

    /// 当前窗口所属服务器连接（项目独立窗口按项目所属服务器解析，空项目也有连接）
    var connection: MacConnection? {
        switch mode {
        case .main: return state.connection(for: ref)
        case .standaloneBot(let ref): return state.pool.connection(for: ref.serverId)
        case .standaloneProject(let windowState): return state.pool.connection(for: windowState.projectRef.serverId)
        }
    }

    /// 当前窗口所属连接的远程文件管理器
    var remoteFiles: RemoteFiles { connection?.session.remoteFiles ?? state.fallbackRemoteFiles }

    var target: ChatTarget? {
        guard let ref, let mirror = connection?.session.mirror else { return nil }
        return mirror.target(for: ref.conversationId)
    }

    /// 主窗口项目会话聊天页是否显示返回项目主页的 ‹ 按钮
    var showsBackToProjectHome: Bool {
        !isStandalone && target?.thread.projectId != nil
    }

    /// 独立窗口隔离键：Bot 独立窗口用会话复合键，项目独立窗口用项目窗口键；主窗口为 nil
    var windowKey: String? {
        switch mode {
        case .main: return nil
        case .standaloneBot(let ref): return ref.compositeKey
        case .standaloneProject(let windowState): return windowState.windowKey
        }
    }

    var isPinned: Bool {
        guard let key = windowKey else { return false }
        return state.pinnedConversationKeys.contains(key)
    }

    /// 输入框聚焦修订号（项目独立窗口按窗口键独立隔离）
    var focusRevision: Int {
        if let projectWindowState {
            return state.focusRevision(forWindowKey: projectWindowState.windowKey)
        }
        return state.focusRevision(for: ref)
    }

    /// 聚焦当前窗口的输入框
    func bumpFocus() {
        if let projectWindowState {
            state.bumpFocus(forWindowKey: projectWindowState.windowKey)
        } else {
            state.bumpFocus(for: ref)
        }
    }

    var moreMenuToggle: Int {
        guard let key = windowKey else { return state.moreMenuToggleRevision }
        return state.moreMenuToggleByBot[key] ?? 0
    }

    var addMenuToggle: Int {
        guard let key = windowKey else { return state.addMenuToggleRevision }
        return state.addMenuToggleByBot[key] ?? 0
    }

    var shortcutsToggle: Int {
        guard let key = windowKey else { return state.shortcutsToggleRevision }
        return state.shortcutsToggleByBot[key] ?? 0
    }

    var botInfoToggle: Int { isMain ? state.botInfoToggleRevision : 0 }
}
