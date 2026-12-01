/// 定容内存缓存：超出容量时只淘汰最久未用的一条（不整体清空，避免长对话滚动时集中重算）
public struct BoundedCache<Key: Hashable, Value> {
    private var storage: [Key: (value: Value, tick: UInt64)] = [:]
    private var tick: UInt64 = 0
    public let capacity: Int

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { storage.count }

    public subscript(key: Key) -> Value? {
        mutating get {
            guard let entry = storage[key] else { return nil }
            tick &+= 1
            storage[key] = (entry.value, tick)
            return entry.value
        }
        set {
            guard let newValue else {
                storage[key] = nil
                return
            }
            // 写入很少（只在未命中时），淘汰时线性找最久未用的即可
            if storage[key] == nil, storage.count >= capacity,
               let oldest = storage.min(by: { $0.value.tick < $1.value.tick })?.key {
                storage[oldest] = nil
            }
            tick &+= 1
            storage[key] = (newValue, tick)
        }
    }
}
