import Foundation
import Observation

/// 最近访问与预挂载会话的 LRU 保活池（Mac 与 iOS 共用）：
/// - Mac 驱动主窗口 `ZStack` 中保活的 `ChatTranscriptView`
/// - iOS 驱动 `UINavigationController` 复用池中预热的 `UIHostingController<ChatView>`
public struct ConversationMountPool: Equatable, Sendable {
    /// 默认最多保活的会话数量（超出按最久未访问淘汰；实测多保活一个会话只增加约 10 MB 以内）
    public static let defaultCapacity = 10
    /// 快照就绪后开始后台空闲预挂载前的等待时长，避免抢占首屏渲染
    public static let prewarmInitialDelay: Duration = .milliseconds(250)
    /// 相邻两个会话预挂载之间的让出间隔，保持列表滚动与交互流畅
    public static let prewarmStepInterval: Duration = .milliseconds(120)

    /// 池容量上限（至少为 1）
    public let capacity: Int
    /// 已挂载的会话 ID 列表，按最久未访问 → 最近访问排序（末尾为最近访问）
    public private(set) var mountedIds: [String] = []
    /// 当前池内会话的无序成员集合（顺序调整时不改变集合，可用于解耦视图重绘）
    public var mountedSet: Set<String> { Set(mountedIds) }

    public init(capacity: Int = Self.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    public func contains(_ id: String) -> Bool {
        mountedIds.contains(id)
    }

    /// 标记指定会话为最近访问；超出容量时淘汰最久未访问的会话并返回被淘汰的 ID
    @discardableResult
    public mutating func touch(_ id: String) -> [String] {
        mountedIds.removeAll { $0 == id }
        mountedIds.append(id)
        return trimOverflow()
    }

    /// 返回侧栏顶部尚未挂载的下一个候选会话 ID（池满时返回 nil）
    public func nextPrewarmCandidate(from railIds: [String]) -> String? {
        guard mountedIds.count < capacity else { return nil }
        return railIds.first { !mountedIds.contains($0) }
    }

    /// 将空闲预挂载完成的会话记入池的最旧端（不挤占用户刚访问的活跃顺序）；已存在或池满时返回 false
    @discardableResult
    public mutating func recordPrewarmed(_ id: String) -> Bool {
        guard mountedIds.count < capacity, !mountedIds.contains(id) else { return false }
        mountedIds.insert(id, at: 0)
        return true
    }

    /// 移除已删除或不再存在的会话，返回被移除的 ID
    @discardableResult
    public mutating func prune(keeping liveIds: Set<String>) -> [String] {
        let removed = mountedIds.filter { !liveIds.contains($0) }
        if !removed.isEmpty {
            mountedIds.removeAll { !liveIds.contains($0) }
        }
        return removed
    }

    /// 释放除指定保留集合外的所有已挂载会话（如 iOS 收到内存警告或字号变化时），返回被淘汰的 ID
    @discardableResult
    public mutating func evictAll(except preservedIds: Set<String> = []) -> [String] {
        let evicted = mountedIds.filter { !preservedIds.contains($0) }
        if !evicted.isEmpty {
            mountedIds.removeAll { !preservedIds.contains($0) }
        }
        return evicted
    }

    private mutating func trimOverflow() -> [String] {
        guard mountedIds.count > capacity else { return [] }
        let overflow = mountedIds.count - capacity
        let evicted = Array(mountedIds.prefix(overflow))
        mountedIds.removeFirst(overflow)
        return evicted
    }
}

/// 面向 SwiftUI 视图层的会话保活控制器：
/// 将内部 LRU 淘汰顺序（`@ObservationIgnored`）与驱动 `ForEach` 挂载的稳定成员集合解耦，
/// 切换已挂载会话时只更新 LRU 顺序，**不改变** `mountedIds` 集合，彻底消除外层容器二次全量重绘。
@MainActor
@Observable
public final class ConversationMountController {
    @ObservationIgnored private var pool: ConversationMountPool
    /// 当前应挂载在视图树中的会话 ID 集合（仅在真正新增或淘汰成员时变化）
    public private(set) var mountedIds: Set<String> = []

    /// 当前按最久未访问 → 最近访问排序的 LRU 序列（只读，不参与视图观察）
    @ObservationIgnored public var lruOrder: [String] { pool.mountedIds }

    public init(capacity: Int = ConversationMountPool.defaultCapacity) {
        self.pool = ConversationMountPool(capacity: capacity)
    }

    public func contains(_ id: String) -> Bool {
        mountedIds.contains(id)
    }

    @discardableResult
    public func touch(_ id: String) -> [String] {
        let evicted = pool.touch(id)
        syncMountedSetIfChanged()
        return evicted
    }

    public func nextPrewarmCandidate(from railIds: [String]) -> String? {
        pool.nextPrewarmCandidate(from: railIds)
    }

    @discardableResult
    public func recordPrewarmed(_ id: String) -> Bool {
        let added = pool.recordPrewarmed(id)
        if added { syncMountedSetIfChanged() }
        return added
    }

    @discardableResult
    public func prune(keeping liveIds: Set<String>) -> [String] {
        let removed = pool.prune(keeping: liveIds)
        if !removed.isEmpty { syncMountedSetIfChanged() }
        return removed
    }

    @discardableResult
    public func evictAll(except preservedIds: Set<String> = []) -> [String] {
        let evicted = pool.evictAll(except: preservedIds)
        if !evicted.isEmpty { syncMountedSetIfChanged() }
        return evicted
    }

    private func syncMountedSetIfChanged() {
        let next = pool.mountedSet
        if mountedIds != next {
            mountedIds = next
        }
    }
}
