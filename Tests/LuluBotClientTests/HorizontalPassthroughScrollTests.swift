#if os(macOS)
import AppKit
@testable import LuluBotDesign
import SwiftUI
import Testing

@Suite("横向透传滚动容器：单手势轴向锁定与 AppKit 嵌套防串扰")
@MainActor
struct HorizontalPassthroughScrollTests {
    private struct RecordedEvent: Equatable {
        let deltaX: CGFloat
        let deltaY: CGFloat
        let phase: NSEvent.Phase
        let momentumPhase: NSEvent.Phase
    }

    /// 记录外层垂直滚动容器收到的滚轮事件，验证是否被横向手势污染或被吞掉纵向手势
    private final class RecordingVerticalScrollView: NSScrollView {
        private(set) var receivedEvents: [RecordedEvent] = []

        override func scrollWheel(with event: NSEvent) {
            receivedEvents.append(RecordedEvent(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                phase: event.phase,
                momentumPhase: event.momentumPhase
            ))
            super.scrollWheel(with: event)
        }
    }

    /// 记录实际送达 `super.scrollWheel(with:)` 的横向事件，验证起手补发、纵向分量归零与完整收尾
    private final class RecordingHorizontalScrollView: PassthroughHorizontalNSScrollView<Int, AnyView> {
        private(set) var consumedEvents: [RecordedEvent] = []

        override func consumeHorizontalScroll(_ event: NSEvent) {
            consumedEvents.append(RecordedEvent(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                phase: event.phase,
                momentumPhase: event.momentumPhase
            ))
            super.consumeHorizontalScroll(event)
        }
    }

    private func makeWheelEvent(
        deltaX: Int32,
        deltaY: Int32,
        phase: CGScrollPhase? = nil,
        momentumPhase: CGMomentumScrollPhase = .none,
        continuous: Bool = true
    ) -> NSEvent {
        let cgEvent = CGEvent(
            scrollWheelEvent2Source: nil,
            units: continuous ? .pixel : .line,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        )!
        cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: continuous ? 1 : 0)
        cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentumPhase.rawValue))
        return NSEvent(cgEvent: cgEvent)!
    }

    /// 构造与聊天流一致的嵌套视图树：外层垂直 NSScrollView 内嵌 PassthroughHorizontalNSScrollView
    private func makeNestedScrollHierarchy(
        contentWidth: CGFloat,
        viewportWidth: CGFloat = 360,
        viewportHeight: CGFloat = 240
    ) -> (outer: RecordingVerticalScrollView, inner: RecordingHorizontalScrollView) {
        let outer = RecordingVerticalScrollView(frame: NSRect(x: 0, y: 0, width: viewportWidth, height: viewportHeight))
        outer.hasVerticalScroller = true
        outer.hasHorizontalScroller = false

        let outerDoc = NSView(frame: NSRect(x: 0, y: 0, width: viewportWidth, height: 1200))
        let inner = RecordingHorizontalScrollView(
            rootView: AnyView(Color.clear.frame(width: contentWidth, height: 120)),
            cacheKey: 1
        )
        inner.frame = NSRect(x: 0, y: 400, width: viewportWidth, height: 120)
        outerDoc.addSubview(inner)
        outer.documentView = outerDoc
        outer.layoutSubtreeIfNeeded()
        // 预先把外层滚到中间位置，避免在边界处掩盖向上/向下的纵向泄漏
        outer.contentView.scroll(to: NSPoint(x: 0, y: 360))
        outer.reflectScrolledClipView(outer.contentView)
        return (outer, inner)
    }

    // MARK: - 状态机纯逻辑单元测试

    @Test("水平主导手势锁定水平消费：含 mayBegin 暂存补发、斜向与中途纵向抖动、ended 与惯性延续，结束后重置状态")
    func axisLockHorizontalGestureWithWobbleAndMomentum() {
        var lock = HorizontalScrollAxisLock()

        // 触碰起手 (0, 0) 先暂存，不误转发给外层
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .mayBegin, momentumPhase: [], canScrollHorizontally: true) == .deferUntilAxisLocked)
        #expect(lock.activeTouchAxis == nil)

        // 首个斜向横向主导位移锁定水平，并补发暂存的 .mayBegin
        #expect(lock.decide(deltaX: -12, deltaY: -3, phase: .began, momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: true))
        #expect(lock.activeTouchAxis == .horizontal)

        // 手势中段出现短暂纵向抖动（|dy| > |dx|）与停顿 (0, 0)，依然保持锁定水平不泄漏
        #expect(lock.decide(deltaX: -1, deltaY: -6, phase: .changed, momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
        #expect(lock.decide(deltaX: 0, deltaY: -4, phase: .changed, momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .stationary, momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))

        // 手指抬起 (0, 0) 必须送达内层水平容器以完成回弹与惯性衔接，并继承到 momentumAxis
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .ended, momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
        #expect(lock.activeTouchAxis == nil)
        #expect(lock.activeMomentumAxis == .horizontal)

        // 惯性阶段即便尾段纵向分量大于横向，依然沿用水平锁定
        #expect(lock.decide(deltaX: -8, deltaY: -2, phase: [], momentumPhase: .began, canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
        #expect(lock.decide(deltaX: -0.5, deltaY: -2.5, phase: [], momentumPhase: .changed, canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: [], momentumPhase: .ended, canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))

        // 惯性结束，状态完全重置
        #expect(lock.activeTouchAxis == nil)
        #expect(lock.activeMomentumAxis == nil)
    }

    @Test("起手 mayBegin 与 began 均为零位移时，首个非零 changed 才锁定轴向并补发前面起手事件")
    func axisLockDefersZeroDeltaBeganUntilFirstChanged() {
        var lock = HorizontalScrollAxisLock()

        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .mayBegin, momentumPhase: [], canScrollHorizontally: true) == .deferUntilAxisLocked)
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .began, momentumPhase: [], canScrollHorizontally: true) == .deferUntilAxisLocked)
        #expect(lock.decide(deltaX: -6, deltaY: -2, phase: .changed, momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: true))
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .ended, momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
    }

    @Test("垂直主导手势（含 |dy| == |dx| 边界）整段透传外层，中途横向抖动与惯性均不触发横滚")
    func axisLockVerticalGesturePassesThroughWholeLifecycle() {
        var lock = HorizontalScrollAxisLock()

        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .mayBegin, momentumPhase: [], canScrollHorizontally: true) == .deferUntilAxisLocked)
        // 45 度角 |dy| == |dx| 优先透传给外层纵向滚动
        #expect(lock.decide(deltaX: -5, deltaY: -5, phase: .began, momentumPhase: [], canScrollHorizontally: true) == .passthroughVertical(flushPending: true))
        #expect(lock.activeTouchAxis == .vertical)

        // 中途横向抖动仍保持透传外层
        #expect(lock.decide(deltaX: -9, deltaY: -1, phase: .changed, momentumPhase: [], canScrollHorizontally: true) == .passthroughVertical(flushPending: false))
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .ended, momentumPhase: [], canScrollHorizontally: true) == .passthroughVertical(flushPending: false))

        // 纵向惯性延续透传并最终重置
        #expect(lock.decide(deltaX: -4, deltaY: -1, phase: [], momentumPhase: .began, canScrollHorizontally: true) == .passthroughVertical(flushPending: false))
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: [], momentumPhase: .ended, canScrollHorizontally: true) == .passthroughVertical(flushPending: false))
        #expect(lock.activeTouchAxis == nil)
        #expect(lock.activeMomentumAxis == nil)
    }

    @Test("无惯性的横向手势结束后，下一次纵向手势独立重新判定且不被上次锁死")
    func axisLockResetsCleanlyForNextGestureWithoutMomentum() {
        var lock = HorizontalScrollAxisLock()

        #expect(lock.decide(deltaX: -10, deltaY: 0, phase: .began, momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .ended, momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
        // 此时未发生惯性，直接开始下一次纵向手势
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .mayBegin, momentumPhase: [], canScrollHorizontally: true) == .deferUntilAxisLocked)
        #expect(lock.decide(deltaX: -1, deltaY: -10, phase: .began, momentumPhase: [], canScrollHorizontally: true) == .passthroughVertical(flushPending: true))
        #expect(lock.activeTouchAxis == .vertical)
        #expect(lock.activeMomentumAxis == nil)
    }

    @Test("横向惯性途中双指触碰产生 mayBegin 先于 momentum.cancelled 到达时，取消事件仍正确送达原惯性轴")
    func axisLockHandlesMayBeginBeforeMomentumCancelled() {
        var lock = HorizontalScrollAxisLock()

        _ = lock.decide(deltaX: -12, deltaY: 0, phase: .began, momentumPhase: [], canScrollHorizontally: true)
        _ = lock.decide(deltaX: 0, deltaY: 0, phase: .ended, momentumPhase: [], canScrollHorizontally: true)
        _ = lock.decide(deltaX: -6, deltaY: 0, phase: [], momentumPhase: .began, canScrollHorizontally: true)

        // 新触碰先到
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .mayBegin, momentumPhase: [], canScrollHorizontally: true) == .deferUntilAxisLocked)
        // 旧惯性取消紧随其后：必须仍然发给水平容器，且不清空新手势暂存的 .mayBegin
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: [], momentumPhase: .cancelled, canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
        #expect(lock.activeMomentumAxis == nil)
        // 新手势随后开始纵向滑动：补发前面暂存的 .mayBegin 给外层
        #expect(lock.decide(deltaX: 0, deltaY: -8, phase: .began, momentumPhase: [], canScrollHorizontally: true) == .passthroughVertical(flushPending: true))
    }

    @Test("仅轻触双指未滑动即取消时，丢弃暂存事件且不打扰内外滚动容器")
    func axisLockDropsPendingWhenCancelledBeforeMovement() {
        var lock = HorizontalScrollAxisLock()

        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .mayBegin, momentumPhase: [], canScrollHorizontally: true) == .deferUntilAxisLocked)
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .cancelled, momentumPhase: [], canScrollHorizontally: true) == .dropPending)
        #expect(lock.activeTouchAxis == nil)
        #expect(lock.activeMomentumAxis == nil)
    }

    @Test("无需横向滚动时（窄表）所有阶段与离散滚轮均直接透传外层")
    func axisLockPassesEverythingThroughWhenNotHorizontallyScrollable() {
        var lock = HorizontalScrollAxisLock()

        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .mayBegin, momentumPhase: [], canScrollHorizontally: false) == .passthroughVertical(flushPending: false))
        #expect(lock.decide(deltaX: -20, deltaY: 0, phase: .began, momentumPhase: [], canScrollHorizontally: false) == .passthroughVertical(flushPending: false))
        #expect(lock.decide(deltaX: -20, deltaY: 0, phase: .changed, momentumPhase: [], canScrollHorizontally: false) == .passthroughVertical(flushPending: false))
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: .ended, momentumPhase: [], canScrollHorizontally: false) == .passthroughVertical(flushPending: false))
        #expect(lock.decide(deltaX: -12, deltaY: 0, phase: [], momentumPhase: .began, canScrollHorizontally: false) == .passthroughVertical(flushPending: false))
        #expect(lock.decide(deltaX: 0, deltaY: 0, phase: [], momentumPhase: .ended, canScrollHorizontally: false) == .passthroughVertical(flushPending: false))
        #expect(lock.decide(deltaX: -12, deltaY: 0, phase: [], momentumPhase: [], canScrollHorizontally: false) == .passthroughVertical(flushPending: false))
    }

    @Test("传统离散鼠标滚轮（无 phase）按单次事件主方向路由")
    func axisLockDiscreteMouseWheelRouting() {
        var lock = HorizontalScrollAxisLock()

        #expect(lock.decide(deltaX: -10, deltaY: -2, phase: [], momentumPhase: [], canScrollHorizontally: true) == .consumeHorizontal(flushPending: false))
        #expect(lock.decide(deltaX: -2, deltaY: -10, phase: [], momentumPhase: [], canScrollHorizontally: true) == .passthroughVertical(flushPending: false))
        #expect(lock.decide(deltaX: -10, deltaY: 0, phase: [], momentumPhase: [], canScrollHorizontally: false) == .passthroughVertical(flushPending: false))
    }

    // MARK: - AppKit 真实事件剥离与嵌套 NSScrollView 验证

    @Test("horizontalOnlyEvent 准确剥离纵向分量并完整保留横向位移、连续性与触控板 phase")
    func horizontalOnlyEventStripsVerticalDeltaAndPreservesPhases() {
        let original = makeWheelEvent(deltaX: -16, deltaY: -5, phase: .changed, continuous: true)
        let sanitized = PassthroughHorizontalNSScrollView<Int, AnyView>.horizontalOnlyEvent(from: original)

        #expect(sanitized.scrollingDeltaX == -16)
        #expect(sanitized.scrollingDeltaY == 0)
        #expect(sanitized.deltaY == 0)
        #expect(sanitized.phase == .changed)
        #expect(sanitized.momentumPhase == [])
        #expect(sanitized.hasPreciseScrollingDeltas == original.hasPreciseScrollingDeltas)

        let momentumOriginal = makeWheelEvent(deltaX: -8, deltaY: -3, momentumPhase: .continuous, continuous: true)
        let momentumSanitized = PassthroughHorizontalNSScrollView<Int, AnyView>.horizontalOnlyEvent(from: momentumOriginal)
        #expect(momentumSanitized.scrollingDeltaX == -8)
        #expect(momentumSanitized.scrollingDeltaY == 0)
        #expect(momentumSanitized.momentumPhase == .changed)
    }

    @Test("宽表横向滑动伴随纵向抖动与惯性时，整段事件均剥离纵向后由内层消费，外层零泄漏")
    func horizontalGestureDoesNotLeakVerticalScrollToOuterList() {
        let (outer, inner) = makeNestedScrollHierarchy(contentWidth: 900)
        let initialOuterY = outer.contentView.bounds.origin.y
        #expect(inner.verticalScrollElasticity == .none)
        #expect(inner.usesPredominantAxisScrolling)

        let events = [
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .mayBegin),
            makeWheelEvent(deltaX: -12, deltaY: -3, phase: .began),
            makeWheelEvent(deltaX: -18, deltaY: -4, phase: .changed),
            // 模拟人手横向滑动中短暂纵向抖动（|dy| > |dx|）
            makeWheelEvent(deltaX: -2, deltaY: -6, phase: .changed),
            makeWheelEvent(deltaX: -14, deltaY: -2, phase: .changed),
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .ended),
            makeWheelEvent(deltaX: -10, deltaY: -2, momentumPhase: .begin),
            // 模拟惯性尾段出现轻微纵向占比大于横向
            makeWheelEvent(deltaX: -1, deltaY: -3, momentumPhase: .continuous),
            makeWheelEvent(deltaX: 0, deltaY: 0, momentumPhase: .end)
        ]

        for event in events {
            inner.scrollWheel(with: event)
        }

        #expect(outer.receivedEvents.isEmpty, "横向手势期间不应向外层列表泄漏任何事件，实际泄漏 \(outer.receivedEvents.count) 条")
        #expect(outer.contentView.bounds.origin.y == initialOuterY, "横向手势不应引起外层列表上下偏移")
        #expect(inner.consumedEvents.count == events.count, "暂存的 .mayBegin 与整段手势/惯性应完整送达内层")
        #expect(inner.consumedEvents.allSatisfy { $0.deltaY == 0 }, "送达内层的横向事件必须已剥离纵向分量")
        #expect(inner.consumedEvents.first?.phase == .mayBegin)
        #expect(inner.consumedEvents[5].phase == .ended)
        #expect(inner.consumedEvents.last?.momentumPhase == .ended)
        #expect(inner.consumedEvents.map(\.deltaX) == [0, -12, -18, -2, -14, 0, -10, -1, 0])
    }

    @Test("宽表在左/右边界继续横向滑动时，仍由横向容器自然处理而不向外层泄漏纵向滚动")
    func wideTableAtHorizontalEdgesDoesNotLeakVerticalScroll() {
        let (outer, inner) = makeNestedScrollHierarchy(contentWidth: 900)
        let initialOuterY = outer.contentView.bounds.origin.y

        // 左边界（x == 0）继续向左拉（deltaX > 0）且携带纵向分量
        for event in [
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .mayBegin),
            makeWheelEvent(deltaX: 16, deltaY: -4, phase: .began),
            makeWheelEvent(deltaX: 12, deltaY: -6, phase: .changed),
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .ended)
        ] {
            inner.scrollWheel(with: event)
        }

        // 滚到右边界后继续向右拉（deltaX < 0）且携带纵向分量
        let maxX = max(0, (inner.documentView?.frame.width ?? 0) - inner.contentView.bounds.width)
        inner.contentView.scroll(to: NSPoint(x: maxX, y: 0))
        inner.reflectScrolledClipView(inner.contentView)
        for event in [
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .mayBegin),
            makeWheelEvent(deltaX: -16, deltaY: -4, phase: .began),
            makeWheelEvent(deltaX: -12, deltaY: -6, phase: .changed),
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .ended)
        ] {
            inner.scrollWheel(with: event)
        }

        #expect(outer.receivedEvents.isEmpty)
        #expect(outer.contentView.bounds.origin.y == initialOuterY)
        #expect(inner.consumedEvents.count == 8)
        #expect(inner.consumedEvents.allSatisfy { $0.deltaY == 0 })
    }

    @Test("宽表上纵向主导滚动伴随轻微横向抖动时，全手势完整透传外层且内层零消费")
    func verticalGesturePassesThroughWithoutHorizontalJitter() {
        let (outer, inner) = makeNestedScrollHierarchy(contentWidth: 900)

        let events = [
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .mayBegin),
            makeWheelEvent(deltaX: -1, deltaY: -12, phase: .began),
            makeWheelEvent(deltaX: -2, deltaY: -16, phase: .changed),
            // 模拟纵向滚动中短暂横向抖动（|dx| > |dy|）
            makeWheelEvent(deltaX: -5, deltaY: -2, phase: .changed),
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .ended)
        ]

        for event in events {
            inner.scrollWheel(with: event)
        }

        #expect(inner.consumedEvents.isEmpty, "纵向主导手势期间内层水平容器不得消费任何帧")
        #expect(outer.receivedEvents.count == events.count, "纵向主导手势应完整透传外层")
        #expect(outer.receivedEvents.first?.phase == .mayBegin)
        #expect(outer.receivedEvents.last?.phase == .ended)
        #expect(outer.receivedEvents.map(\.deltaY) == [0, -12, -16, -2, 0])
    }

    @Test("宽表接收离散无 phase 滚轮时，横向剥离纵向由内层消费，纵向直接透传外层")
    func wideTableDiscreteWheelSeparatesHorizontalAndVertical() {
        let (outer, inner) = makeNestedScrollHierarchy(contentWidth: 900)

        inner.scrollWheel(with: makeWheelEvent(deltaX: -30, deltaY: -10, continuous: true))
        inner.scrollWheel(with: makeWheelEvent(deltaX: -4, deltaY: -36, continuous: true))

        #expect(inner.consumedEvents == [RecordedEvent(deltaX: -30, deltaY: 0, phase: [], momentumPhase: [])])
        #expect(outer.receivedEvents == [RecordedEvent(deltaX: -4, deltaY: -36, phase: [], momentumPhase: [])])
    }

    @Test("窄表无需横向滚动时，横向与纵向滚轮全部直接透传给外层")
    func narrowTablePassesAllEventsThrough() {
        let (outer, inner) = makeNestedScrollHierarchy(contentWidth: 240, viewportWidth: 360)

        let events = [
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .mayBegin),
            makeWheelEvent(deltaX: -12, deltaY: -2, phase: .began),
            makeWheelEvent(deltaX: -10, deltaY: -1, phase: .changed),
            makeWheelEvent(deltaX: 0, deltaY: 0, phase: .ended)
        ]

        for event in events {
            inner.scrollWheel(with: event)
        }

        #expect(inner.consumedEvents.isEmpty)
        #expect(outer.receivedEvents.count == events.count)
    }
}
#endif
