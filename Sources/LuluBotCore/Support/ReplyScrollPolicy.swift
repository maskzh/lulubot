import CoreGraphics

/// 收到回复时的滚动目标
public enum ReplyScrollTarget: Equatable, Sendable {
    /// 滚到底部，整条回复完整可见
    case bottom
    /// 回复顶部对齐视口顶部，方便从头阅读
    case replyTop
}

/// 收到回复时按回复高度与视口高度决定滚动目标
public enum ReplyScrollPolicy {
    /// - Parameters:
    ///   - rowHeights: 回复各行的实测高度，nil 表示该行尚未实例化（位于可见区之外）
    ///   - viewportHeight: 聊天视口的可读高度
    /// - Returns: 滚动目标；输入异常（无行、视口或高度非法、全部实测为 0）时返回 nil，不滚动
    public static func target(rowHeights: [CGFloat?], viewportHeight: CGFloat) -> ReplyScrollTarget? {
        guard !rowHeights.isEmpty, viewportHeight.isFinite, viewportHeight > 0 else { return nil }
        var total: CGFloat = 0
        var hasUnmeasured = false
        for height in rowHeights {
            guard let height else {
                hasUnmeasured = true
                continue
            }
            guard height.isFinite, height >= 0 else { return nil }
            total += height
        }
        if total > viewportHeight { return .replyTop }
        // 有行未实例化说明回复延伸出可见区，按长回复处理；若实际放得下，滚到回复顶部也会被内容末端截停，效果等同滚底
        if hasUnmeasured { return .replyTop }
        return total > 0 ? .bottom : nil
    }
}
