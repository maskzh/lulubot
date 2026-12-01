import Foundation

/// 固定容量的消息去重器：防止 WebSocket 重推或断线重连导致的重复任务投递
public struct IMMessageDeduplicator: Sendable {
    /// 默认保留最近处理过的消息 ID 上限
    public static let defaultCapacity = 512

    private let capacity: Int
    private var seen: Set<String> = []
    private var order: [String] = []

    public init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// 首次见到该 key 时记录并返回 true；重复时返回 false
    @discardableResult
    public mutating func insertIfNew(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        guard seen.insert(key).inserted else { return false }
        order.append(key)
        if order.count > capacity {
            let evicted = order.removeFirst()
            seen.remove(evicted)
        }
        return true
    }

    public func contains(_ key: String) -> Bool {
        seen.contains(key)
    }
}
