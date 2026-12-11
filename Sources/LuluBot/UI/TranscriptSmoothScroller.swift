import AppKit
import LuluBotCore
import QuartzCore
import LuluBotDesign
import SwiftUI

/// 列表行在底层 NSTableView 中的定位信息（用于精准读取行矩形并校验表状态同步）
struct TranscriptTableRowLocation {
    let rowIndex: Int
    let expectedTotalRows: Int
}

/// 面向 SwiftUI `List` 底层 `NSScrollView` 的原生平滑滚动执行器：
/// - 使用 `NSAnimationContext` + `clipView.animator().setBoundsOrigin` 替代被系统忽略动画的 `proxy.scrollTo`
/// - 自动尊重系统「减弱动态效果」与翻转坐标系 / 安全区 `contentInsets`
/// - 监听 `willStartLiveScrollNotification`，用户主动滚轮/触控板滚动时立即定格当前帧并打断程序跟随
@MainActor
final class TranscriptSmoothScroller {
    /// 平滑滚动动画时长（秒）
    static let smoothDuration: TimeInterval = 0.30
    /// 平滑缓出贝塞尔曲线控制点（快启缓停，贴近原生 macOS 惯性减速手感）
    private static let timingControlPoint1 = (x: Float(0.22), y: Float(1.0))
    private static let timingControlPoint2 = (x: Float(0.36), y: Float(1.0))
    /// 目标坐标去重与到达判定的容差（pt）
    private static let targetTolerance: CGFloat = TranscriptScrollGeometry.defaultTargetTolerance

    private weak var scrollView: NSScrollView?
    private var liveScrollObserver: NSObjectProtocol?
    private var endLiveScrollObserver: NSObjectProtocol?
    /// 当前正在进行的平滑动画目标纵坐标，用于跟随窗口内防抖去重
    private var activeTargetY: CGFloat?
    /// 动画代际编号，用于识别已被新动画或用户滚动取代的旧 completionHandler
    private var animationGeneration: UInt64 = 0

    /// 用户主动开始触控板/滚轮滚动时的回调
    var onUserScrollBegan: (() -> Void)?
    /// 用户结束触控板/滚轮实时滚动时的回调
    var onUserScrollEnded: (() -> Void)?

    isolated deinit {
        if let liveScrollObserver {
            NotificationCenter.default.removeObserver(liveScrollObserver)
        }
        if let endLiveScrollObserver {
            NotificationCenter.default.removeObserver(endLiveScrollObserver)
        }
    }

    /// 绑定当前 List 对应的 NSScrollView（重复传入同一实例时幂等跳过）
    func attach(_ candidate: NSScrollView) {
        guard scrollView !== candidate else { return }
        detachObserver()
        scrollView = candidate
        candidate.isHidden = isScrollViewHidden
        liveScrollObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: candidate,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleLiveScrollWillStart()
            }
        }
        endLiveScrollObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: candidate,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.onUserScrollEnded?()
            }
        }
    }

    /// 控制底层 NSScrollView 原生显隐：保留在窗口视图树中，零拔插、零重建行高与 KeyViewLoop，且完全不拦截滚轮与命中测试
    private var isScrollViewHidden = false

    func setScrollViewHidden(_ hidden: Bool) {
        isScrollViewHidden = hidden
        if let scrollView, scrollView.isHidden != hidden {
            scrollView.isHidden = hidden
        }
    }

    /// 滚到底部；若当前无法获取有效 NSScrollView/documentView，返回 false 供调用方回退 proxy.scrollTo
    func scrollToBottom(animated: Bool) -> Bool {
        guard let scrollView, let metrics = viewportMetrics(for: scrollView),
              let targetY = TranscriptScrollGeometry.bottomOriginY(for: metrics) else {
            return false
        }
        scroll(scrollView, toY: targetY, animated: animated)
        return true
    }

    /// 滚到指定行顶部（避开顶部安全区，可选附加顶部留白）；若行尚未在 NSTableView 实例化或行数未同步，返回 false 供安全回退
    func scrollToRowTop(location: TranscriptTableRowLocation, topMargin: CGFloat = 0, animated: Bool) -> Bool {
        guard let (scrollView, rowRect, metrics) = resolvedRowGeometry(for: location),
              let targetY = TranscriptScrollGeometry.rowTopOriginY(
                  rowMinY: rowRect.minY,
                  rowMaxY: rowRect.maxY,
                  metrics: metrics,
                  topMargin: topMargin
              ) else {
            return false
        }
        scroll(scrollView, toY: targetY, animated: animated)
        return true
    }

    /// 滚到指定行垂直居中于可视安全区；若行尚未在 NSTableView 实例化或行数未同步，返回 false 供安全回退
    func scrollToRowCenter(location: TranscriptTableRowLocation, animated: Bool) -> Bool {
        guard let (scrollView, rowRect, metrics) = resolvedRowGeometry(for: location),
              let targetY = TranscriptScrollGeometry.rowCenterOriginY(
                  rowMinY: rowRect.minY,
                  rowMaxY: rowRect.maxY,
                  metrics: metrics
              ) else {
            return false
        }
        scroll(scrollView, toY: targetY, animated: animated)
        return true
    }

    private func resolvedRowGeometry(
        for location: TranscriptTableRowLocation
    ) -> (NSScrollView, NSRect, ScrollViewportMetrics)? {
        guard let scrollView,
              let tableView = scrollView.documentView as? NSTableView,
              tableView.numberOfRows == location.expectedTotalRows,
              location.rowIndex >= 0,
              location.rowIndex < tableView.numberOfRows,
              tableView.rowView(atRow: location.rowIndex, makeIfNecessary: false) != nil else {
            return nil
        }
        let rowRect = tableView.rect(ofRow: location.rowIndex)
        guard rowRect.height > 0,
              let metrics = viewportMetrics(for: scrollView) else {
            return nil
        }
        return (scrollView, rowRect, metrics)
    }

    /// 立即取消正在进行的程序平滑滚动并定格在当前帧（供显式跳转回退 proxy.scrollTo 前清理旧动画）
    func cancelActiveAnimation() {
        cancelActiveAnimationPreservingVisiblePosition()
    }

    private func scroll(_ scrollView: NSScrollView, toY targetY: CGFloat, animated: Bool) {
        let clipView = scrollView.contentView
        let currentY = clipView.bounds.origin.y
        let targetOrigin = NSPoint(x: clipView.bounds.origin.x, y: targetY)
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !shouldAnimate {
            animationGeneration &+= 1
            activeTargetY = nil
            if abs(currentY - targetY) > Self.targetTolerance {
                clipView.setBoundsOrigin(targetOrigin)
                scrollView.reflectScrolledClipView(clipView)
            }
            return
        }

        // 已在目标位置或已有同目标动画进行中时直接跳过，避免跟随窗口重复重置引起抖动
        if TranscriptScrollGeometry.shouldSkipAnimation(
            currentY: currentY,
            targetY: targetY,
            activeTargetY: activeTargetY,
            tolerance: Self.targetTolerance
        ) {
            return
        }

        animationGeneration &+= 1
        let generation = animationGeneration
        activeTargetY = targetY

        let timingFunction = CAMediaTimingFunction(
            controlPoints: Self.timingControlPoint1.x,
            Self.timingControlPoint1.y,
            Self.timingControlPoint2.x,
            Self.timingControlPoint2.y
        )

        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.smoothDuration
            context.timingFunction = timingFunction
            context.allowsImplicitAnimation = true
            clipView.animator().setBoundsOrigin(targetOrigin)
        } completionHandler: { [weak self, weak scrollView] in
            Task { @MainActor in
                guard let self, self.animationGeneration == generation else { return }
                self.activeTargetY = nil
                if let scrollView {
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }
        }
    }

    private func handleLiveScrollWillStart() {
        cancelActiveAnimationPreservingVisiblePosition()
        onUserScrollBegan?()
    }

    /// 停止正在进行的程序平滑滚动并定格在当前肉眼可见帧，避免松手或打断时跳到旧终点
    private func cancelActiveAnimationPreservingVisiblePosition() {
        guard activeTargetY != nil, let scrollView else { return }
        animationGeneration &+= 1
        activeTargetY = nil

        let clipView = scrollView.contentView
        let visibleOrigin = clipView.layer?.presentation()?.bounds.origin ?? clipView.bounds.origin
        let clampedY: CGFloat
        if let metrics = viewportMetrics(for: scrollView),
           let clamped = TranscriptScrollGeometry.clampOriginY(visibleOrigin.y, for: metrics) {
            clampedY = clamped
        } else {
            clampedY = visibleOrigin.y
        }
        let frozenOrigin = NSPoint(x: visibleOrigin.x, y: clampedY)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            clipView.animator().setBoundsOrigin(frozenOrigin)
        }
        scrollView.reflectScrolledClipView(clipView)
    }

    private func viewportMetrics(for scrollView: NSScrollView) -> ScrollViewportMetrics? {
        guard let documentView = scrollView.documentView else { return nil }
        let clipView = scrollView.contentView
        let insets = clipView.contentInsets
        return ScrollViewportMetrics(
            documentHeight: documentView.frame.height,
            clipHeight: clipView.bounds.height,
            insetTop: insets.top,
            insetBottom: insets.bottom,
            isFlipped: documentView.isFlipped
        )
    }

    /// 解除绑定：共享滚动视图换给其他会话前调用，避免后台会话响应别人的滚动
    func detach() {
        cancelActiveAnimationPreservingVisiblePosition()
        detachObserver()
        scrollView = nil
    }

    private func detachObserver() {
        if let liveScrollObserver {
            NotificationCenter.default.removeObserver(liveScrollObserver)
            self.liveScrollObserver = nil
        }
        if let endLiveScrollObserver {
            NotificationCenter.default.removeObserver(endLiveScrollObserver)
            self.endLiveScrollObserver = nil
        }
    }
}

/// 零尺寸探针视图：挂载在 List 内部行上，通过 `enclosingScrollView` 精确定位当前 List 所属的 NSScrollView（按 Bot 严格隔离）
struct TranscriptScrollViewFinder: NSViewRepresentable {
    let onResolve: (NSScrollView) -> Void

    func makeNSView(context: Context) -> ProbeNSView {
        let view = ProbeNSView()
        view.onResolve = onResolve
        return view
    }

    func updateNSView(_ nsView: ProbeNSView, context: Context) {
        nsView.onResolve = onResolve
        nsView.resolveIfNeeded()
    }

    final class ProbeNSView: NSView {
        var onResolve: ((NSScrollView) -> Void)?
        private weak var resolvedScrollView: NSScrollView?

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            resolveIfNeeded()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            resolveIfNeeded()
        }

        override func layout() {
            super.layout()
            resolveIfNeeded()
        }

        func resolveIfNeeded() {
            guard window != nil else { return }
            if let existing = resolvedScrollView, existing.window === window {
                return
            }
            if let enclosing = enclosingScrollView {
                resolvedScrollView = enclosing
                onResolve?(enclosing)
            }
        }
    }
}
