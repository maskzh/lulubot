import SwiftUI

/// 鹿鹿角色头像：完整形象（圆脸 + 耳朵 + 鹿角，图形定义见 FawnFacePainter），不裁圆框
struct LuluAvatar: View {
    let size: CGFloat
    /// true：圆脸占满头像位，耳朵与鹿角伸出头像位；false：整个角色缩进头像位
    var overflows = true

    var body: some View {
        let bounds = FawnFacePainter.characterBounds
        let unit = overflows ? size : size / max(bounds.width, bounds.height)
        Canvas { context, _ in
            context.withCGContext { ctx in
                FawnFacePainter.drawCharacter(
                    in: ctx,
                    rect: CGRect(x: -bounds.minX * unit, y: -bounds.minY * unit, width: unit, height: unit)
                )
            }
        }
        .frame(width: bounds.width * unit, height: bounds.height * unit)
        // 伸出模式下让圆脸与头像位重合（画布比头像位大，默认居中会把圆脸压低）
        .offset(y: overflows ? (bounds.midY - 0.5) * unit : 0)
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 鹿角伸出头像位顶部的高度（含线帽），布局时据此预留空间
    static func rise(for size: CGFloat) -> CGFloat {
        size * FawnFacePainter.antlerRise
    }
}
