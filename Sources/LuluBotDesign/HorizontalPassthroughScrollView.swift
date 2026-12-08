#if os(macOS)
import AppKit
#endif
import SwiftUI

#if os(macOS)
/// 单次触控板滚动手势的轴向锁定状态
enum HorizontalScrollAxis: Equatable {
    /// 由当前水平容器独占消费（纵向分量归零，不向父级泄漏）
    case horizontal
    /// 交由外层垂直滚动容器处理
    case vertical
}

/// 单帧滚轮事件的路由决策
enum HorizontalScrollRouteDecision: Equatable {
    /// 轴向尚未确定（如 `.mayBegin` 或无位移的 `.began`），暂存当前事件等待首个有效位移
    case deferUntilAxisLocked
    /// 由当前水平容器消费；`flushPending` 为 true 时先按顺序补发暂存的起手事件
    case consumeHorizontal(flushPending: Bool)
    /// 透传给父级垂直滚动容器；`flushPending` 为 true 时先按顺序补发暂存的起手事件
    case passthroughVertical(flushPending: Bool)
    /// 手势在确定轴向前即结束或取消，仅丢弃暂存事件且不打扰任何滚动容器
    case dropPending
}

/// 单手势轴向锁定状态机：
/// 解决 macOS 触控板双指左右滑动带微小纵向分量或中途短暂抖动时，
/// 逐帧判定导致外层垂直 `List` 与内层水平 `NSScrollView` 互相抢夺、丢失 `.ended` 与打断惯性的问题。
struct HorizontalScrollAxisLock {
    private var touchAxis: HorizontalScrollAxis?
    private var momentumAxis: HorizontalScrollAxis?
    private var hasPendingTouchEvents = false

    /// 供测试观察当前锁定状态
    var activeTouchAxis: HorizontalScrollAxis? { touchAxis }
    var activeMomentumAxis: HorizontalScrollAxis? { momentumAxis }

    mutating func reset() {
        touchAxis = nil
        momentumAxis = nil
        hasPendingTouchEvents = false
    }

    mutating func decide(
        deltaX: CGFloat,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        canScrollHorizontally: Bool
    ) -> HorizontalScrollRouteDecision {
        // 1. 传统离散滚轮（非触控板手势）：无生命周期，按单次事件方向路由
        if phase.isEmpty && momentumPhase.isEmpty {
            reset()
            guard canScrollHorizontally, abs(deltaX) > abs(deltaY) else {
                return .passthroughVertical(flushPending: false)
            }
            return .consumeHorizontal(flushPending: false)
        }

        // 2. 惯性阶段：沿用本次手势已锁定的轴向，不因尾段轻微斜向抖动切换目标容器
        if !momentumPhase.isEmpty {
            return decideMomentum(
                deltaX: deltaX,
                deltaY: deltaY,
                momentumPhase: momentumPhase,
                canScrollHorizontally: canScrollHorizontally
            )
        }

        // 3. 触控板手指接触阶段（mayBegin / began / changed / stationary / ended / cancelled）
        return decideTouch(
            deltaX: deltaX,
            deltaY: deltaY,
            phase: phase,
            canScrollHorizontally: canScrollHorizontally
        )
    }

    private mutating func decideMomentum(
        deltaX: CGFloat,
        deltaY: CGFloat,
        momentumPhase: NSEvent.Phase,
        canScrollHorizontally: Bool
    ) -> HorizontalScrollRouteDecision {
        let isTerminal = momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled)

        // 若此前手指阶段已锁定但尚未转入惯性，兜底继承
        if momentumAxis == nil, let touchAxis {
            momentumAxis = touchAxis
            self.touchAxis = nil
        }

        // 惯性阶段在空闲状态直接到达（例如光标在滚动途中滑入表格）：按首个有效位移判定
        if momentumAxis == nil {
            if !canScrollHorizontally {
                if !isTerminal { momentumAxis = .vertical }
                return .passthroughVertical(flushPending: false)
            }
            if deltaX != 0 || deltaY != 0 {
                momentumAxis = Self.axis(deltaX: deltaX, deltaY: deltaY)
            } else {
                return .passthroughVertical(flushPending: false)
            }
        }

        let resolved = momentumAxis ?? .vertical
        if isTerminal {
            momentumAxis = nil
        }
        return resolved == .horizontal
            ? .consumeHorizontal(flushPending: false)
            : .passthroughVertical(flushPending: false)
    }

    private mutating func decideTouch(
        deltaX: CGFloat,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        canScrollHorizontally: Bool
    ) -> HorizontalScrollRouteDecision {
        // 新手势触碰：保留可能正在收尾的旧 momentumAxis，避免 `.mayBegin` 先于 `momentum.cancelled` 到达时丢失惯性取消目标
        if phase.contains(.mayBegin) {
            touchAxis = nil
            hasPendingTouchEvents = false
            if !canScrollHorizontally {
                touchAxis = .vertical
                return .passthroughVertical(flushPending: false)
            }
            if deltaX == 0 && deltaY == 0 {
                hasPendingTouchEvents = true
                return .deferUntilAxisLocked
            }
            let axis = Self.axis(deltaX: deltaX, deltaY: deltaY)
            touchAxis = axis
            return route(axis, flushPending: false)
        }

        if phase.contains(.began) {
            // 若紧接在已暂存的 `.mayBegin` 之后，保留暂存队列一起补发；否则作为独立新手势清理旧态
            if !(hasPendingTouchEvents && touchAxis == nil) {
                touchAxis = nil
                hasPendingTouchEvents = false
            }
            momentumAxis = nil
            if !canScrollHorizontally {
                touchAxis = .vertical
                return .passthroughVertical(flushPending: consumePendingFlag())
            }
            if deltaX == 0 && deltaY == 0 {
                hasPendingTouchEvents = true
                return .deferUntilAxisLocked
            }
            let axis = Self.axis(deltaX: deltaX, deltaY: deltaY)
            touchAxis = axis
            return route(axis, flushPending: consumePendingFlag())
        }

        if phase.contains(.ended) || phase.contains(.cancelled) {
            if let axis = touchAxis {
                touchAxis = nil
                momentumAxis = phase.contains(.ended) ? axis : nil
                return route(axis, flushPending: consumePendingFlag())
            }
            momentumAxis = nil
            if hasPendingTouchEvents {
                hasPendingTouchEvents = false
                return .dropPending
            }
            return .passthroughVertical(flushPending: false)
        }

        // `.changed` / `.stationary`
        if let axis = touchAxis {
            return route(axis, flushPending: false)
        }
        if !canScrollHorizontally {
            touchAxis = .vertical
            return .passthroughVertical(flushPending: consumePendingFlag())
        }
        if deltaX == 0 && deltaY == 0 {
            hasPendingTouchEvents = true
            return .deferUntilAxisLocked
        }
        let axis = Self.axis(deltaX: deltaX, deltaY: deltaY)
        touchAxis = axis
        return route(axis, flushPending: consumePendingFlag())
    }

    private mutating func consumePendingFlag() -> Bool {
        let had = hasPendingTouchEvents
        hasPendingTouchEvents = false
        return had
    }

    private func route(_ axis: HorizontalScrollAxis, flushPending: Bool) -> HorizontalScrollRouteDecision {
        axis == .horizontal
            ? .consumeHorizontal(flushPending: flushPending)
            : .passthroughVertical(flushPending: flushPending)
    }

    private static func axis(deltaX: CGFloat, deltaY: CGFloat) -> HorizontalScrollAxis {
        abs(deltaX) > abs(deltaY) ? .horizontal : .vertical
    }
}

/// 仅消费横向滚轮的轻量水平滚动容器：SwiftUI List 内嵌 ScrollView(.horizontal) 在 macOS 上会截断纵向滚轮，
/// 此容器采用单手势轴向锁定：
/// - 内容未超宽或纵向主导时整段手势透传给外层 List，上下滚动顺滑且表格不横向抖动；
/// - 横向主导时锁定整段手势（含惯性），并剥离纵向分量，彻底避免被外层 List 上下滚动打断；
/// - 通过 `cacheKey` 缓存拟合尺寸，避免反复同步触发 `NSHostingController.sizeThatFits`。
struct HorizontalPassthroughScrollView<CacheKey: Equatable, Content: View>: NSViewRepresentable {
    let cacheKey: CacheKey
    /// 是否紧贴内容自然宽度（窄表格为 true，代码块为 false 撑满容器）
    var hugsContentWidth: Bool = false
    let content: Content

    init(cacheKey: CacheKey, hugsContentWidth: Bool = false, @ViewBuilder content: () -> Content) {
        self.cacheKey = cacheKey
        self.hugsContentWidth = hugsContentWidth
        self.content = content()
    }

    func makeNSView(context: Context) -> PassthroughHorizontalNSScrollView<CacheKey, Content> {
        PassthroughHorizontalNSScrollView(rootView: content, cacheKey: cacheKey)
    }

    func updateNSView(_ scrollView: PassthroughHorizontalNSScrollView<CacheKey, Content>, context: Context) {
        scrollView.update(rootView: content, cacheKey: cacheKey)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PassthroughHorizontalNSScrollView<CacheKey, Content>, context: Context) -> CGSize? {
        let fitting = nsView.contentFittingSize()
        let naturalWidth = ceil(fitting.width)
        let width: CGFloat
        if hugsContentWidth {
            width = min(proposal.width ?? naturalWidth, naturalWidth)
        } else {
            width = proposal.width ?? naturalWidth
        }
        return CGSize(width: max(1, width), height: max(1, ceil(fitting.height)))
    }
}

class PassthroughHorizontalNSScrollView<CacheKey: Equatable, Content: View>: NSScrollView {
    /// 判断内容宽度超出视口宽度的容差（pt），避免像素取整把窄表误判为可横滚
    private static var horizontalOverflowTolerance: CGFloat { 1 }
    /// 未定轴期间最多暂存的起手事件数量（覆盖 `.mayBegin` + 无位移 `.began`）
    private static var maxPendingEvents: Int { 4 }

    private let hostingController: NSHostingController<AnyView>
    private var lastCacheKey: CacheKey
    private var cachedFittingSize: CGSize?
    private var axisLock = HorizontalScrollAxisLock()
    private var pendingEvents: [NSEvent] = []

    init(rootView: Content, cacheKey: CacheKey) {
        let controller = NSHostingController(rootView: AnyView(rootView.fixedSize()))
        controller.sizingOptions = []
        self.hostingController = controller
        self.lastCacheKey = cacheKey
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = false
        hasHorizontalScroller = true
        autohidesScrollers = true
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .automatic
        usesPredominantAxisScrolling = true
        contentView.drawsBackground = false
        documentView = controller.view
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func update(rootView: Content, cacheKey: CacheKey) {
        if lastCacheKey != cacheKey {
            lastCacheKey = cacheKey
            cachedFittingSize = nil
            hostingController.rootView = AnyView(rootView.fixedSize())
        }
        if cachedFittingSize == nil {
            syncDocumentSize()
        }
    }

    func contentFittingSize() -> CGSize {
        if let cachedFittingSize {
            syncDocumentSize(knownFit: cachedFittingSize)
            return cachedFittingSize
        }
        let fit = hostingController.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        cachedFittingSize = fit
        syncDocumentSize(knownFit: fit)
        return fit
    }

    override func layout() {
        super.layout()
        if let cachedFittingSize {
            syncDocumentSize(knownFit: cachedFittingSize)
        } else {
            _ = contentFittingSize()
        }
    }

    private func syncDocumentSize(knownFit: CGSize? = nil) {
        let fit = knownFit ?? contentFittingSize()
        let target = NSSize(width: max(1, ceil(fit.width)), height: max(1, ceil(fit.height)))
        if hostingController.view.frame.size != target {
            hostingController.view.setFrameSize(target)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let canScrollHorizontally = (documentView?.frame.width ?? 0) > contentView.bounds.width + Self.horizontalOverflowTolerance
        let decision = axisLock.decide(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            phase: event.phase,
            momentumPhase: event.momentumPhase,
            canScrollHorizontally: canScrollHorizontally
        )

        switch decision {
        case .deferUntilAxisLocked:
            if event.phase.contains(.mayBegin) {
                pendingEvents.removeAll(keepingCapacity: true)
            }
            if pendingEvents.count < Self.maxPendingEvents {
                pendingEvents.append(event)
            }

        case .dropPending:
            pendingEvents.removeAll(keepingCapacity: true)

        case .consumeHorizontal(let flushPending):
            if flushPending, !pendingEvents.isEmpty {
                let queued = pendingEvents
                pendingEvents.removeAll(keepingCapacity: true)
                for queuedEvent in queued {
                    consumeHorizontalScroll(Self.horizontalOnlyEvent(from: queuedEvent))
                }
            }
            consumeHorizontalScroll(Self.horizontalOnlyEvent(from: event))

        case .passthroughVertical(let flushPending):
            if flushPending, !pendingEvents.isEmpty {
                let queued = pendingEvents
                pendingEvents.removeAll(keepingCapacity: true)
                for queuedEvent in queued {
                    nextResponder?.scrollWheel(with: queuedEvent)
                }
            }
            nextResponder?.scrollWheel(with: event)
        }
    }

    /// 消费已剥离纵向分量的水平滚轮事件（拆为方法便于子类/单测精确验证送达 super 的完整事件流）
    func consumeHorizontalScroll(_ event: NSEvent) {
        super.scrollWheel(with: event)
    }

    /// 剥离滚轮事件的纵向分量（Axis 1），保留横向位移与完整触控板 phase/momentumPhase，
    /// 防止 AppKit 嵌套 NSScrollView 将残留的 `scrollingDeltaY` 转发给外层垂直列表。
    static func horizontalOnlyEvent(from event: NSEvent) -> NSEvent {
        guard event.scrollingDeltaY != 0 || event.deltaY != 0 else { return event }
        guard let copy = event.cgEvent?.copy() else { return event }
        copy.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        copy.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: 0)
        copy.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0)
        return NSEvent(cgEvent: copy) ?? event
    }
}
#else
/// 触屏上直接用系统横向滚动
struct HorizontalPassthroughScrollView<CacheKey: Equatable, Content: View>: View {
    let cacheKey: CacheKey
    var hugsContentWidth: Bool = false
    let content: Content

    init(cacheKey: CacheKey, hugsContentWidth: Bool = false, @ViewBuilder content: () -> Content) {
        self.cacheKey = cacheKey
        self.hugsContentWidth = hugsContentWidth
        self.content = content()
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) { content }
    }
}
#endif
