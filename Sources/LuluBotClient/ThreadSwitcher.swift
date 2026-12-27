import Foundation
import LuluBotCore

/// 话题切换列表中的单项：话题元数据、未读数与忙闲态
public struct ThreadSwitchItem: Identifiable, Equatable, Sendable {
    public let thread: BotThread
    public let unreadCount: Int
    public let isBusy: Bool

    public var id: String { thread.id }

    public init(thread: BotThread, unreadCount: Int, isBusy: Bool) {
        self.thread = thread
        self.unreadCount = unreadCount
        self.isBusy = isBusy
    }
}

/// 聊天窗口「新建话题」（⌥⌘N / 话题菜单）入口裁决：项目话题统一在项目主页管理
public enum NewThreadShortcutDecision: Equatable, Sendable {
    /// 主窗口正停留在项目主页：走项目主页懒创建草稿
    case startProjectDraft
    /// 当前为私聊话题：允许新建私聊话题
    case startPrivateThread
    /// 项目话题、系统后台话题或未知话题：聊天页不提供新建话题入口
    case denied
}

/// 顶栏话题切换入口的共享展示状态：仅私聊话题展示入口与话题计数，项目与系统后台话题一律关闭。
@MainActor
public struct ThreadSwitcherPresentation: Equatable, Sendable {
    public let allowsThreadSwitching: Bool
    public let items: [ThreadSwitchItem]

    public init(mirror: EngineMirror, bot: Bot, threadId: String) {
        let allowed = mirror.allowsThreadSwitching(threadId: threadId)
        self.allowsThreadSwitching = allowed
        self.items = allowed ? mirror.switchItems(for: bot) : []
    }
}

extension EngineMirror {
    /// 复用 `allowsThreadSwitching` 裁决聊天页新建话题入口，避免从项目话题聊天页绕过项目主页新建草稿或私聊话题
    public func newThreadShortcutDecision(threadId: String?, isOnProjectHome: Bool) -> NewThreadShortcutDecision {
        if isOnProjectHome { return .startProjectDraft }
        guard let threadId, allowsThreadSwitching(threadId: threadId) else { return .denied }
        return .startPrivateThread
    }

    /// 该 Bot 可切换的开放话题（默认话题置顶，其余按最近活跃倒序）
    public func switchItems(for bot: Bot) -> [ThreadSwitchItem] {
        openThreads(for: bot.id).map { thread in
            ThreadSwitchItem(
                thread: thread,
                unreadCount: unreadCount(for: thread.id),
                isBusy: isThreadBusy(thread.id)
            )
        }
    }
}
