import Foundation

/// Mac 全局划词手势判定状态机（参考 Easydict 避坑策略，纯值类型便于单测）：
/// - 仅识别三种有效划词手势：有效左键拖拽（连续多次 dragged 且位移超过阈值）、双击选词、三击选段；
/// - 过滤单击、轻微手抖、右键与按键打断，避免误弹。
public struct SelectionTriggerEvaluator: Sendable, Equatable {
    /// 判定为有效拖拽选词所需的最少 dragged 事件数（配合最小位移过滤手抖，兼容 macOS 合并事件）
    public static let minDragEventCount = 1
    /// 判定为有效拖拽选词的最小欧氏距离（pt）
    public static let minDragDistance: CGFloat = 8
    /// 允许触发选词的多击次数范围（双击选词、三击选段）
    public static let validMultiClickCounts: ClosedRange<Int> = 2...3

    private var mouseDownPoint: CGPoint?
    private var dragEventCount = 0
    private var maxDragDistance: CGFloat = 0

    public init() {}

    /// 记录左键按下，重置上一轮手势状态
    public mutating func recordLeftMouseDown(at point: CGPoint) {
        mouseDownPoint = point
        dragEventCount = 0
        maxDragDistance = 0
    }

    /// 记录左键拖拽轨迹与最大位移
    public mutating func recordLeftMouseDragged(at point: CGPoint) {
        guard let origin = mouseDownPoint else { return }
        dragEventCount += 1
        let distance = hypot(point.x - origin.x, point.y - origin.y)
        if distance > maxDragDistance {
            maxDragDistance = distance
        }
    }

    /// 左键抬起时判定本次手势是否应触发选区读取，并清空本轮状态
    public mutating func evaluateLeftMouseUp(at point: CGPoint, clickCount: Int) -> Bool {
        defer { reset() }
        guard let origin = mouseDownPoint else { return false }
        let finalDistance = max(maxDragDistance, hypot(point.x - origin.x, point.y - origin.y))
        if dragEventCount >= Self.minDragEventCount, finalDistance >= Self.minDragDistance {
            return true
        }
        return Self.validMultiClickCounts.contains(clickCount)
    }

    /// 收到右键、按键或焦点切换时中止本轮手势
    public mutating func reset() {
        mouseDownPoint = nil
        dragEventCount = 0
        maxDragDistance = 0
    }
}

/// 划词浮条显示期间的自动收起策略（仅在浮条可见时启用，平时零高频事件开销）
public struct SelectionPopupVisibility: Sendable, Equatable {
    /// 累计滚轮纵向位移超过该阈值时收起浮条（pt）
    public static let maxScrollDelta: CGFloat = 80
    /// 鼠标移出浮条外扩该半径范围时收起浮条（pt）
    public static let expandedDismissRadius: CGFloat = 120

    private var accumulatedScrollY: CGFloat = 0

    public init() {}

    public mutating func reset() {
        accumulatedScrollY = 0
    }

    /// 滚轮滚动累计超过阈值返回 true（应收起）
    public mutating func shouldDismissOnScroll(deltaY: CGFloat) -> Bool {
        accumulatedScrollY += deltaY
        return abs(accumulatedScrollY) > Self.maxScrollDelta
    }

    /// 鼠标离开浮条外扩安全区域返回 true（应收起）
    public static func shouldDismissOnMouseMove(point: CGPoint, panelFrame: CGRect) -> Bool {
        let safeArea = panelFrame.insetBy(dx: -Self.expandedDismissRadius, dy: -Self.expandedDismissRadius)
        return !safeArea.contains(point)
    }
}

/// 划词浮条在屏幕上的安全定位计算（优先贴近鼠标抬起点上方，顶边放不下时翻到下方，并钳制在可见屏内）
public enum SelectionPopupLayout {
    /// 浮条与鼠标抬起点的垂直间距（pt）
    public static let verticalGap: CGFloat = 14
    /// 浮条距离屏幕可见边缘的最小安全边距（pt）
    public static let screenEdgeMargin: CGFloat = 8

    public static func panelFrame(anchor: CGPoint, panelSize: CGSize, visibleScreen: CGRect) -> CGRect {
        let minX = visibleScreen.minX + screenEdgeMargin
        let maxX = max(minX, visibleScreen.maxX - screenEdgeMargin - panelSize.width)
        let x = min(max(anchor.x - panelSize.width / 2, minX), maxX)

        // macOS 屏幕坐标系 Y 向上递增：优先放在光标上方，放不下时翻转到光标下方
        let preferredAboveY = anchor.y + verticalGap
        let fallbackBelowY = anchor.y - verticalGap - panelSize.height
        let minY = visibleScreen.minY + screenEdgeMargin
        let maxY = max(minY, visibleScreen.maxY - screenEdgeMargin - panelSize.height)

        let rawY = preferredAboveY <= maxY ? preferredAboveY : fallbackBelowY
        let y = min(max(rawY, minY), maxY)
        return CGRect(x: x.rounded(), y: y.rounded(), width: panelSize.width, height: panelSize.height)
    }

    /// 浮条原地展开（点「更多」）后的位置：左边缘不动向右变宽，右侧放不下时整体左移并钳制在可见屏内
    public static func expandedFrame(current: CGRect, panelSize: CGSize, visibleScreen: CGRect) -> CGRect {
        let minX = visibleScreen.minX + screenEdgeMargin
        let maxX = max(minX, visibleScreen.maxX - screenEdgeMargin - panelSize.width)
        let x = min(max(current.minX, minX), maxX)
        return CGRect(x: x.rounded(), y: current.minY, width: panelSize.width, height: panelSize.height)
    }

    /// 悬停 Bot 名称气泡定位：水平对齐悬停按钮中心，优先放在主浮条上方，顶边放不下时翻到下方
    public static func tooltipFrame(
        anchorCenterX: CGFloat,
        panelFrame: CGRect,
        tooltipSize: CGSize,
        visibleScreen: CGRect,
        overlap: CGFloat = 0
    ) -> CGRect {
        let minX = visibleScreen.minX + screenEdgeMargin
        let maxX = max(minX, visibleScreen.maxX - screenEdgeMargin - tooltipSize.width)
        let x = min(max(anchorCenterX - tooltipSize.width / 2, minX), maxX)

        let preferredAboveY = panelFrame.maxY - overlap
        let fallbackBelowY = panelFrame.minY - tooltipSize.height + overlap
        let minY = visibleScreen.minY + screenEdgeMargin
        let maxY = max(minY, visibleScreen.maxY - screenEdgeMargin - tooltipSize.height)

        let rawY = preferredAboveY <= maxY ? preferredAboveY : fallbackBelowY
        let y = min(max(rawY, minY), maxY)
        return CGRect(x: x.rounded(), y: y.rounded(), width: tooltipSize.width, height: tooltipSize.height)
    }
}

/// 划词浮条采集黑名单（参考 Easydict：排除访达文件选择、手机投屏与截图辅助浮层，避免误弹或破坏截图剪贴板）
public enum SelectionCapturePolicy {
    /// 不应触发划词浮条的应用 Bundle ID 集合
    public static let ignoredBundleIdentifiers: Set<String> = [
        "com.apple.finder",
        "com.apple.ScreenContinuity",
        "com.catchingnow.andfiles.fusionhost",
        "com.catchingnow.andfiles.phonescreenhost",
        "com.electron.lark.helper",
    ]

    public static func shouldIgnoreBundle(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return false }
        return ignoredBundleIdentifiers.contains(bundleIdentifier)
    }
}
