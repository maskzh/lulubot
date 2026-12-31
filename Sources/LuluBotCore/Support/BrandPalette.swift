import Foundation

/// 品牌色的唯一数值来源（sRGB 分量）：SwiftUI `BrandTheme.accent`、AppKit 桥接与菜单栏位图都从这里取，
/// 与 AppBundle/Assets.xcassets 的 AccentColor 取值一致，改动时两处同步
public enum BrandPalette {
    /// 鹿皮焦糖色红色分量
    public static let accentRed: Double = 0.69
    /// 鹿皮焦糖色绿色分量
    public static let accentGreen: Double = 0.42
    /// 鹿皮焦糖色蓝色分量
    public static let accentBlue: Double = 0.19
}
