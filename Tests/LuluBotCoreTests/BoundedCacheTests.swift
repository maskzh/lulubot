import Testing
@testable import LuluBotCore

@Suite("按条目淘汰的内存缓存")
struct BoundedCacheTests {
    @Test func 超出容量只淘汰最久未用的一条() {
        var cache = BoundedCache<String, Int>(capacity: 3)
        cache["a"] = 1
        cache["b"] = 2
        cache["c"] = 3
        // 访问 a 后，最久未用的是 b
        _ = cache["a"]
        cache["d"] = 4
        #expect(cache["a"] == 1)
        #expect(cache["b"] == nil)
        #expect(cache["c"] == 3)
        #expect(cache["d"] == 4)
        #expect(cache.count == 3)
    }

    @Test func 覆盖已有键不淘汰其他条目() {
        var cache = BoundedCache<String, Int>(capacity: 2)
        cache["a"] = 1
        cache["b"] = 2
        cache["a"] = 10
        #expect(cache["a"] == 10)
        #expect(cache["b"] == 2)
        #expect(cache.count == 2)
    }
}
