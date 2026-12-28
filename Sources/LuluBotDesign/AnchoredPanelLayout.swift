import CoreGraphics

/// 浮动浮层相对锚点的位置
public enum AnchoredPanelPlacement: Sendable {
    /// 锚点上方，左缘对齐（输入框的 @ 菜单）
    case aboveLeading
    /// 锚点上方，水平居中（输入框上方的状态提示）
    case aboveCenter
}

/// Mac `anchoredPanel` 定位纯函数（屏幕坐标，y 轴向上）：底边锚定在锚点上方，并在窗口可用区域内钳制 X / Y
public enum AnchoredPanelLayout {
    /// 计算浮层可见内容（不含阴影透明余量）的屏幕原点
    public static func visibleOrigin(
        visibleSize: CGSize,
        anchor: CGRect,
        placement: AnchoredPanelPlacement,
        spacing: CGFloat,
        limits: CGRect
    ) -> CGPoint {
        let proposedX: CGFloat = switch placement {
        case .aboveLeading: anchor.minX
        case .aboveCenter: anchor.midX - visibleSize.width / 2
        }
        let proposedY = anchor.maxY + spacing
        let clampedX = min(max(proposedX, limits.minX), max(limits.minX, limits.maxX - visibleSize.width))
        let clampedY = min(max(proposedY, limits.minY), max(limits.minY, limits.maxY - visibleSize.height))
        return CGPoint(x: clampedX, y: clampedY)
    }

    /// 锚点上方到窗口可用区域顶边之间的实际可用高度（至少为 0）
    public static func availableHeight(above anchor: CGRect, spacing: CGFloat, limits: CGRect) -> CGFloat {
        max(0, limits.maxY - (anchor.maxY + spacing))
    }

    /// 计算浮层窗口 frame（四周含阴影透明余量 `margin`）
    public static func panelFrame(
        visibleSize: CGSize,
        anchor: CGRect,
        placement: AnchoredPanelPlacement,
        spacing: CGFloat,
        limits: CGRect,
        margin: CGFloat
    ) -> CGRect {
        let origin = visibleOrigin(
            visibleSize: visibleSize,
            anchor: anchor,
            placement: placement,
            spacing: spacing,
            limits: limits
        )
        return CGRect(
            x: origin.x - margin,
            y: origin.y - margin,
            width: visibleSize.width + margin * 2,
            height: visibleSize.height + margin * 2
        )
    }
}
