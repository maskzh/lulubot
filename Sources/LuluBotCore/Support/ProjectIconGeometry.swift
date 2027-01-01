import Foundation

/// 项目图标几何规格（SwiftUI `ProjectIconTile` 与菜单栏位图共用）：连续圆角方块 + 项目名首字 + 右下角负责人小头像角标
public enum ProjectIconGeometry {
    /// 方块圆角占边长比例（连续圆角，接近系统 App 图标观感）
    public static let cornerRatio: CGFloat = 0.28
    /// 首字字号占边长比例
    public static let glyphRatio: CGFloat = 0.46
    /// 负责人角标直径占边长比例
    public static let badgeRatio: CGFloat = 0.42
    /// 角标向右下溢出方块的距离占边长比例
    public static let badgeOverhangRatio: CGFloat = 0.2

    /// 项目名首字（去掉首尾空白，拉丁字母转大写）
    public static func initial(of name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? ""
    }
}
