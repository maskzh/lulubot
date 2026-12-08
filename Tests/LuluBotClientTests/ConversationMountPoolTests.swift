import LuluBotClient
import Observation
import Synchronization
import Testing

@Suite("ConversationMountPool LRU 与预挂载调度")
struct ConversationMountPoolTests {
    @Test("touch 维护 LRU 顺序并在超容时淘汰最久未访问项")
    func touchPromotesAndEvictsOldest() {
        var pool = ConversationMountPool(capacity: 3)
        #expect(pool.touch("a").isEmpty)
        #expect(pool.touch("b").isEmpty)
        #expect(pool.touch("c").isEmpty)
        // 访问 a 后，b 成为最久未访问
        #expect(pool.touch("a").isEmpty)
        #expect(pool.mountedIds == ["b", "c", "a"])

        let evicted = pool.touch("d")
        #expect(evicted == ["b"])
        #expect(pool.mountedIds == ["c", "a", "d"])
    }

    @Test("预挂载按侧栏顺序选取未挂载项，且记入最旧端不挤占活跃会话")
    func prewarmFollowsRailOrderWithoutDisplacingActive() {
        var pool = ConversationMountPool(capacity: 3)
        let rail = ["lulu", "codex", "pi", "extra"]
        pool.touch("lulu")

        #expect(pool.nextPrewarmCandidate(from: rail) == "codex")
        #expect(pool.recordPrewarmed("codex") == true)
        #expect(pool.nextPrewarmCandidate(from: rail) == "pi")
        #expect(pool.recordPrewarmed("pi") == true)
        // 池已满，不再返回候选
        #expect(pool.nextPrewarmCandidate(from: rail) == nil)
        #expect(pool.recordPrewarmed("extra") == false)
        // 后续访问新会话时优先淘汰预挂载项，保留用户活跃访问的 lulu
        let evicted = pool.touch("extra")
        #expect(evicted == ["pi"])
        #expect(pool.contains("lulu"))
    }

    @Test("prune 与 evictAll 正确清理已删除或非活跃会话")
    func pruneAndEvictPreserveRequestedIds() {
        var pool = ConversationMountPool(capacity: 4)
        pool.touch("a")
        pool.touch("b")
        pool.touch("c")

        #expect(pool.prune(keeping: ["a", "c"]) == ["b"])
        #expect(pool.mountedIds == ["a", "c"])

        #expect(pool.evictAll(except: ["c"]) == ["a"])
        #expect(pool.mountedIds == ["c"])
    }

    @Test("ConversationMountController 切换已挂载会话只更新 LRU 顺序，不触发 mountedIds 观察变更")
    @MainActor
    func controllerTouchExistingDoesNotNotifyObservers() {
        let controller = ConversationMountController(capacity: 3)
        controller.touch("a")
        controller.touch("b")
        controller.touch("c")
        #expect(controller.mountedIds == Set(["a", "b", "c"]))

        let didNotify = Mutex(false)
        withObservationTracking {
            _ = controller.mountedIds
        } onChange: {
            didNotify.withLock { $0 = true }
        }

        // 切换至已在池中的会话：LRU 顺序更新，但 mountedIds 集合未变，不触发外部观察者重绘
        let evictedExisting = controller.touch("a")
        #expect(evictedExisting.isEmpty)
        #expect(controller.lruOrder == ["b", "c", "a"])
        #expect(didNotify.withLock { $0 } == false)

        // 切入新会话导致淘汰 b：集合变化，正常通知观察者
        let evictedNew = controller.touch("d")
        #expect(evictedNew == ["b"])
        #expect(controller.mountedIds == Set(["c", "a", "d"]))
        #expect(didNotify.withLock { $0 } == true)
    }
}
