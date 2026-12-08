import Foundation

/// iOS 整条回复右滑引用的纯几何与手势判定策略（无 UI 依赖，可直接单测）
public enum ReplySwipeQuotePolicy {
    /// 屏幕左边缘为系统返回手势预留的避让宽度（pt）
    public static let edgeBackExclusionWidth: CGFloat = 32
    /// 触发引用回复所需的阻尼后右移距离阈值（pt）
    public static let triggerThreshold: CGFloat = 48
    /// 整条回复跟随右滑的最大视觉位移上限（pt）
    public static let maxTranslation: CGFloat = 64
    /// 超过触发阈值后继续右拉的阻尼斜率
    public static let resistanceFactor: CGFloat = 0.45
    /// 判定为水平右滑主导所需的横向/纵向速度最小比值
    public static let horizontalDominanceRatio: CGFloat = 1.25
    /// 激活右滑引用所需的最小向右速度（pt/s）
    public static let minimumHorizontalVelocity: CGFloat = 15
    /// 内部横向滚动容器贴近左边缘的容差（pt）
    public static let scrollEdgeTolerance: CGFloat = 1

    /// 判定右滑手势是否应启动：避开左边缘系统返回区，且向右水平速度明显主导纵向速度
    public static func shouldBegin(
        startX: CGFloat,
        velocityX: CGFloat,
        velocityY: CGFloat
    ) -> Bool {
        guard startX > edgeBackExclusionWidth else { return false }
        guard velocityX > minimumHorizontalVelocity else { return false }
        return abs(velocityX) > abs(velocityY) * horizontalDominanceRatio
    }

    /// 判定是否应避让给嵌套的横向滚动视图（如代码块、表格）：仅在可横滚且尚未回到最左端时让内部先滚
    public static func shouldDeferToInnerHorizontalScroll(
        contentWidth: CGFloat,
        boundsWidth: CGFloat,
        contentOffsetX: CGFloat,
        adjustedLeftInset: CGFloat
    ) -> Bool {
        guard contentWidth > boundsWidth + scrollEdgeTolerance else { return false }
        return contentOffsetX > -adjustedLeftInset + scrollEdgeTolerance
    }

    /// 将手指原始水平位移映射为带弹性上限的视觉位移（阈值内 1:1 跟手，超过阈值后渐近上限）
    public static func dampedTranslation(for rawTranslationX: CGFloat) -> CGFloat {
        guard rawTranslationX > 0 else { return 0 }
        if rawTranslationX <= triggerThreshold {
            return rawTranslationX
        }
        let headroom = maxTranslation - triggerThreshold
        guard headroom > 0 else { return triggerThreshold }
        let overflow = rawTranslationX - triggerThreshold
        let scale = headroom / resistanceFactor
        return triggerThreshold + headroom * (overflow / (overflow + scale))
    }

    /// 归一化拉动进度（0...1），用于驱动引用指示徽章的渐显与缩放
    public static func progress(for dampedX: CGFloat) -> CGFloat {
        guard triggerThreshold > 0 else { return 0 }
        return min(max(dampedX / triggerThreshold, 0), 1)
    }

    /// 阻尼后位移是否已达到触发引用的阈值
    public static func isTriggered(dampedX: CGFloat) -> Bool {
        dampedX >= triggerThreshold
    }

    /// 从一组有序列表行的引用分组 ID 中筛选出属于同一条目标消息的所有下标
    public static func matchingIndices(
        in rowQuoteIds: [String?],
        targetQuoteId: String
    ) -> [Int] {
        guard !targetQuoteId.isEmpty else { return [] }
        return rowQuoteIds.indices.filter { rowQuoteIds[$0] == targetQuoteId }
    }

    /// 计算引用指示徽章的垂直中心坐标：将联动回复的外包区间裁剪到可视区域后再居中，确保超长回复徽章始终可见
    public static func indicatorCenterY(
        groupMinY: CGFloat,
        groupMaxY: CGFloat,
        visibleMinY: CGFloat,
        visibleMaxY: CGFloat
    ) -> CGFloat {
        let clampedMinY = max(groupMinY, visibleMinY)
        let clampedMaxY = min(groupMaxY, visibleMaxY)
        if clampedMinY <= clampedMaxY {
            return (clampedMinY + clampedMaxY) / 2
        }
        return (groupMinY + groupMaxY) / 2
    }
}
