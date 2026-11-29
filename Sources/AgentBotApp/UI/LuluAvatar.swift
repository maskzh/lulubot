import SwiftUI

/// 鹿鹿角色头像（图形定义见 FawnFacePainter）：与其他 Bot 同尺寸的浅品牌色圆底，圆内是缩小的鹿鹿，鹿角伸出圆的上沿
struct LuluAvatar: View {
    let size: CGFloat
    /// true：鹿角伸出圆形；false：整个角色缩进头像位（玻璃控件内、渲染成位图时用，伸出的部分会被盖住或裁掉）
    var overflows = true

    /// 圆脸直径占圆底直径的比例（耳朵恰好收在圆内）
    private static let headScale: CGFloat = 0.72
    /// 圆脸顶部距圆底顶部的距离（占圆底直径），留出鹿角根部的位置
    private static let headTop: CGFloat = 0.15

    var body: some View {
        if overflows {
            badge
        } else {
            fitted
        }
    }

    private var badge: some View {
        let unit = size * Self.headScale
        let rise = Self.rise(for: size)
        return ZStack(alignment: .top) {
            Circle()
                .fill(BrandTheme.subtleTintFill)
                .frame(width: size, height: size)
                .padding(.top, rise)
            character(rect: CGRect(x: (size - unit) / 2, y: rise + size * Self.headTop, width: unit, height: unit))
                .frame(width: size, height: size + rise)
        }
        // 画布向上扩出鹿角伸出的高度，再上移回去，让圆底与头像位重合
        .frame(width: size, height: size + rise)
        .offset(y: -rise / 2)
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var fitted: some View {
        let bounds = FawnFacePainter.characterBounds
        let unit = size / max(bounds.width, bounds.height)
        return character(rect: CGRect(x: -bounds.minX * unit, y: -bounds.minY * unit, width: unit, height: unit))
            .frame(width: bounds.width * unit, height: bounds.height * unit)
            .frame(width: size, height: size)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func character(rect: CGRect) -> some View {
        Canvas { context, _ in
            context.withCGContext { ctx in
                FawnFacePainter.drawCharacter(in: ctx, rect: rect)
            }
        }
    }

    /// 鹿角伸出圆底顶部的高度（含线帽），布局时据此预留空间
    static func rise(for size: CGFloat) -> CGFloat {
        max(0, size * (headScale * FawnFacePainter.antlerRise - headTop))
    }
}
