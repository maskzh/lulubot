import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 首页导航栏服务器按钮图标：服务器图标 + 连接状态角标，渲染成固定尺寸图片供标准系统 UIBarButtonItem 使用
@MainActor
enum ServerStatusBarIcon {
    /// 图标画布边长（点）
    private static let canvasSize: CGFloat = 24
    /// 服务器图标字号
    private static let iconPointSize: CGFloat = 18
    /// 角标圆点外描边宽度（与背景同色，形成挖空感）
    private static let dotRingWidth: CGFloat = 1.5
    /// 角标圆点相对画布右下角的偏移（点），留出描边不贴边
    private static let dotOffset = CGSize(width: -1, height: -1)
    /// 渲染倍率：按 3x 生成避免导航栏图标发虚
    private static let renderScale: CGFloat = 3

    /// 按指定深浅色生成 24pt 按钮图片
    static func image(icon: ServerIcon, status: ServerConnectionStatus, style: UIUserInterfaceStyle) -> UIImage {
        let content = Image(systemName: icon.symbolName)
            .font(.system(size: Self.iconPointSize, weight: .medium))
            .foregroundStyle(Color.primary)
            .frame(width: Self.canvasSize, height: Self.canvasSize)
            .overlay(alignment: .bottomTrailing) {
                if status != .connected {
                    Circle()
                        .fill(status.badgeColor)
                        .frame(width: DS.Bubble.typingDotSize, height: DS.Bubble.typingDotSize)
                        .overlay(Circle().stroke(DS.Surface.pageBackground, lineWidth: Self.dotRingWidth))
                        .offset(x: Self.dotOffset.width, y: Self.dotOffset.height)
                }
            }
            .environment(\.colorScheme, style == .dark ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = Self.renderScale
        guard let cgImage = renderer.cgImage else { return UIImage() }
        return UIImage(cgImage: cgImage, scale: Self.renderScale, orientation: .up).withRenderingMode(.alwaysOriginal)
    }
}
