import AppKit
import QuartzCore

extension Notification.Name {
    /// 调试验收：展开对话的全部历史轮次（测长会话滚动）
    static let debugLoadAllTurns = Notification.Name("LuluBotDebugLoadAllTurns")
}

/// 调试验收：在窗口里找到对话滚动视图，用 CADisplayLink 逐帧匀速滚动（先到顶再回底），统计帧间隔与掉帧；
/// wheel 模式逐帧投递带阶段的连续滚轮事件（同触控板），会触发 onScrollPhaseChange 与悬停更新，

/// 结果写到 LULUBOT_SNAPSHOT_DIR/scroll-<tag>.json。仅 LULUBOT_DEBUG_UI=1 时可触发
@MainActor
final class ScrollBenchmark: NSObject {
    /// 匀速滚动速度（pt/s），接近触控板快速拖动
    private static let speed: CGFloat = 2400
    /// 单程最长时长（秒），防止长对话跑太久
    private static let maxLegSeconds: CFTimeInterval = 8
    /// 帧间隔超过期望间隔的倍数即记为一次掉帧
    private static let hitchFactor: Double = 1.5

    private static var current: ScrollBenchmark?

    private let scrollView: NSScrollView
    private let tag: String
    /// 是否用滚轮事件驱动（否则直接移动 clip view）
    private let usesWheel: Bool
    /// 当前这一程是否已发出 began 阶段
    private var legBegan = false
    /// 测量前的窗口层级：窗口被其他 App 遮挡时 CADisplayLink 会暂停，测量期间临时置顶
    private var originalLevel: NSWindow.Level = .normal
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var legStart: CFTimeInterval = 0
    private var goingUp = true
    private var intervals: [Double] = []
    private var expectedIntervals: [Double] = []
    private var startCPU: Double = 0
    /// 指针停在窗口内的帧数（悬停命中测试会随内容滚过指针而触发，是结果波动的主要来源）
    private var pointerInsideFrames = 0
    /// 滚动过程中记录的上一次文档高度（用于检测滚动条抖动）
    private var lastObservedDocumentHeight: CGFloat = 0
    /// 滚动过程中文档高度发生突变的次数（目标为 0）
    private var heightMutations = 0
    /// 滚动过程中单次最大的文档高度跳变幅度（pt）
    private var maxHeightJumpPt: CGFloat = 0

    private init(scrollView: NSScrollView, tag: String, usesWheel: Bool) {
        self.scrollView = scrollView
        self.tag = tag
        self.usesWheel = usesWheel
    }

    static func run(in window: NSWindow?, tag: String, usesWheel: Bool = false) {
        guard current == nil, let root = window?.contentView,
              let target = tallestScrollView(in: root) else { return }
        let bench = ScrollBenchmark(scrollView: target, tag: tag, usesWheel: usesWheel)
        current = bench
        bench.start()
    }

    /// 向对话滚动视图投递一次真实的像素滚轮事件（正值向上滚），走与用户滚动相同的事件路径
    static func wheel(in window: NSWindow?, deltaY: Int32) {
        guard let root = window?.contentView, let target = tallestScrollView(in: root),
              let cgEvent = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: deltaY, wheel2: 0, wheel3: 0),
              let event = NSEvent(cgEvent: cgEvent) else { return }
        target.scrollWheel(with: event)
    }

    /// 把对话滚到文档的指定比例处（0 为顶部，1 为底部）
    static func scroll(in window: NSWindow?, toFraction fraction: Double) {
        guard let root = window?.contentView, let target = tallestScrollView(in: root) else { return }
        let clip = target.contentView
        let maxY = max(0, (target.documentView?.frame.height ?? 0) - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: maxY * min(max(fraction, 0), 1)))
        target.reflectScrolledClipView(clip)
    }

    /// 导出对话滚动位置（离底距离、文档高度）到 LULUBOT_SNAPSHOT_DIR/state-<tag>.json
    static func dumpState(in window: NSWindow?, tag: String) {
        guard let root = window?.contentView, let target = tallestScrollView(in: root),
              let dir = ProcessInfo.processInfo.environment["LULUBOT_SNAPSHOT_DIR"] else { return }
        let clip = target.contentView
        let docHeight = target.documentView?.frame.height ?? 0
        let result: [String: Double] = [
            "insetTop": Double(target.contentInsets.top + clip.contentInsets.top),
            "insetBottom": Double(target.contentInsets.bottom + clip.contentInsets.bottom),
            "offsetY": Double(clip.bounds.origin.y),
            "documentHeight": Double(docHeight),
            "distanceFromBottom": Double(docHeight - clip.bounds.maxY)
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("state-\(tag).json"))
    }

    /// 文档高度最大的竖向滚动视图即对话记录（可见的那一个）
    /// 主窗口 LRU 保活的其他 Bot 对话以 opacity 0 叠在下面：沿祖先链检查图层透明度，排除它们
    private static func isEffectivelyVisible(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let v = current {
            if v.alphaValue == 0 || (v.layer?.opacity ?? 1) == 0 { return false }
            current = v.superview
        }
        var layer = view.layer
        while let l = layer {
            if l.opacity == 0 || l.isHidden { return false }
            layer = l.superlayer
        }
        return true
    }

    private static func tallestScrollView(in view: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func visit(_ v: NSView) {
            if let s = v as? NSScrollView, s.hasVerticalScroller || s.documentView != nil, !s.isHiddenOrHasHiddenAncestor,
               isEffectivelyVisible(s), let doc = s.documentView,
               doc.frame.height > (best?.documentView?.frame.height ?? 0) {
                best = s
            }
            v.subviews.forEach(visit)
        }
        visit(view)
        return best
    }

    private func start() {
        if let window = scrollView.window {
            originalLevel = window.level
            window.level = .floating
            window.orderFrontRegardless()
        }
        let link = scrollView.displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = link.timestamp
        if lastTimestamp == 0 {
            lastTimestamp = now
            legStart = now
            startCPU = Self.mainThreadCPUSeconds()
            lastObservedDocumentHeight = scrollView.documentView?.frame.height ?? 0
            return
        }
        let dt = now - lastTimestamp
        lastTimestamp = now
        intervals.append(dt)
        if scrollView.window?.frame.contains(NSEvent.mouseLocation) == true { pointerInsideFrames += 1 }
        expectedIntervals.append(link.targetTimestamp - link.timestamp)

        let currentDocHeight = scrollView.documentView?.frame.height ?? 0
        let heightDelta = abs(currentDocHeight - lastObservedDocumentHeight)
        if heightDelta > 0.5 {
            heightMutations += 1
            maxHeightJumpPt = max(maxHeightJumpPt, heightDelta)
            lastObservedDocumentHeight = currentDocHeight
        }

        let clip = scrollView.contentView
        let maxY = max(0, (scrollView.documentView?.frame.height ?? 0) - clip.bounds.height)
        // SwiftUI 的文档视图是翻转坐标：y=0 在顶部
        let flipped = scrollView.documentView?.isFlipped ?? true
        var y = clip.bounds.origin.y
        let delta = Self.speed * CGFloat(dt) * (goingUp == flipped ? -1 : 1)
        if usesWheel {
            // 滚轮正值向文档顶部滚动
            sendWheel(deltaY: Int32(goingUp ? Self.speed * CGFloat(dt) : -Self.speed * CGFloat(dt)), phase: legBegan ? .changed : .began)
            legBegan = true
            y = clip.bounds.origin.y
        } else {
            y = min(max(0, y + delta), maxY)
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
            scrollView.reflectScrolledClipView(clip)
        }

        // 滚轮模式下内容可以略微越界回弹，按 1pt 容差判断到头
        let reachedEnd = goingUp ? (flipped ? y <= 1 : y >= maxY - 1) : (flipped ? y >= maxY - 1 : y <= 1)
        if reachedEnd || now - legStart > Self.maxLegSeconds {
            if usesWheel {
                sendWheel(deltaY: 0, phase: .ended)
                legBegan = false
            }
            if goingUp {
                goingUp = false
                legStart = now
            } else {
                finish(documentHeight: scrollView.documentView?.frame.height ?? 0)
            }
        }
    }

    /// 当前（主）线程累计 CPU 时间（秒）
    private static func mainThreadCPUSeconds() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let port = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds)
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000_000
    }

    private func sendWheel(deltaY: Int32, phase: CGScrollPhase) {
        guard let cgEvent = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: deltaY, wheel2: 0, wheel3: 0) else { return }
        cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        guard let event = NSEvent(cgEvent: cgEvent) else { return }
        scrollView.scrollWheel(with: event)
    }

    private func finish(documentHeight: CGFloat) {
        link?.invalidate()
        link = nil
        scrollView.window?.level = originalLevel
        Self.current = nil
        let expected = expectedIntervals.sorted()[expectedIntervals.count / 2]
        let hitches = intervals.filter { $0 > expected * Self.hitchFactor }
        let total = intervals.reduce(0, +)
        // 掉帧耗时比：超出期望间隔的累计时长 / 总时长（同 Instruments hitch time ratio，单位 ms/s）
        let hitchMs = intervals.reduce(0) { $0 + max(0, $1 - expected) } * 1000
        let sorted = intervals.sorted()
        // 主线程 CPU 占用（ms/s）：不受其他进程争用影响，比帧率更稳定
        let cpuMsPerS = (Self.mainThreadCPUSeconds() - startCPU) * 1000 / total
        let result: [String: Any] = [
            "tag": tag,
            "documentHeight": Double(documentHeight),
            "frames": intervals.count,
            "seconds": total,
            "avgFps": Double(intervals.count) / total,
            "targetFps": 1 / expected,
            "hitchFrames": hitches.count,
            "heightMutations": heightMutations,
            "maxHeightJumpPt": Double(maxHeightJumpPt),
            "mainCpuMsPerS": cpuMsPerS,
            "pointerInside": Double(pointerInsideFrames) / Double(intervals.count),
            "hitchRatioMsPerS": hitchMs / total,
            "p50Ms": sorted[sorted.count / 2] * 1000,
            "p95Ms": sorted[Int(Double(sorted.count) * 0.95)] * 1000,
            "p99Ms": sorted[Int(Double(sorted.count) * 0.99)] * 1000,
            "maxMs": (sorted.last ?? 0) * 1000
        ]
        guard let dir = ProcessInfo.processInfo.environment["LULUBOT_SNAPSHOT_DIR"],
              let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("scroll-\(tag).json"))
    }
}
