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

extension EngineMirror {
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
