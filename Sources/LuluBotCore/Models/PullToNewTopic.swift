import Foundation

/// 聊天页底部继续上拉开启新话题的判定（与平台无关，iOS 列表只负责上报越界距离）
public enum PullToNewTopic {
    /// 拉过这个距离（pt）松手即开启新话题
    public static let threshold: Double = 110

    /// 越过底部继续上拉的距离（未越过为 0）
    /// - offsetY：当前滚动偏移；viewportHeight：可视高度；contentHeight：内容高度；insetTop / insetBottom：生效的上下边距
    public static func overscroll(
        offsetY: Double,
        viewportHeight: Double,
        contentHeight: Double,
        insetTop: Double,
        insetBottom: Double
    ) -> Double {
        // 内容不满一屏时最大偏移就是顶部
        let maxOffsetY = max(contentHeight + insetBottom - viewportHeight, -insetTop)
        return max(0, offsetY - maxOffsetY)
    }

    /// 提示的进度（0...1），到 1 即可松手触发
    public static func progress(overscroll: Double) -> Double {
        min(1, max(0, overscroll / threshold))
    }

    /// 松手时是否触发
    public static func shouldTrigger(overscroll: Double) -> Bool {
        overscroll >= threshold
    }
}
