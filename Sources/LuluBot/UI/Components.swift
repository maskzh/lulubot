import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 缓存本地头像图片，避免视图刷新时反复读盘解码
@MainActor
enum AvatarImageCache {
    private static var cache: [String: NSImage] = [:]

    static func image(at path: String, remoteFiles: RemoteFiles) -> NSImage? {
        // 远程时后台下载头像；缓存按所属连接解析出的本机路径作键，避免不同服务器同路径头像串图
        guard let local = remoteFiles.cached(path) else {
            Task { await remoteFiles.fetch(URL(fileURLWithPath: path)) }
            return nil
        }
        if let cached = cache[local] { return cached }
        guard let loaded = NSImage(contentsOfFile: local) else { return nil }
        cache[local] = loaded
        return loaded
    }
}


/// 梅花鹿斑点装饰：围绕中心主体（头像、图标）的一圈淡焦糖光晕，两侧散落大小深浅不一的斑点，
/// 呼应鹿鹿额头的斑点。只作点缀，不参与交互；区域为正方形，主体居中
struct FawnSpots: View {
    /// 斑点：相对区域中心的偏移、直径（占区域边长）与不透明度；
    /// 手工排布成左右不对称、大小深浅不一的散落感，避开中间图标（|dx| ≥ 0.27）与下方标题（dy ≤ 0.1）
    private static let spots: [(dx: CGFloat, dy: CGFloat, d: CGFloat, opacity: Double)] = [
        (-0.36, -0.16, 0.068, 0.32), (-0.43, -0.02, 0.04, 0.2), (-0.3, 0.05, 0.032, 0.38),
        (-0.27, -0.27, 0.026, 0.16), (-0.46, -0.21, 0.022, 0.12),
        (0.34, -0.2, 0.058, 0.26), (0.41, -0.06, 0.036, 0.36), (0.3, 0.04, 0.045, 0.18),
        (0.28, -0.31, 0.022, 0.3), (0.46, 0.06, 0.024, 0.14)
    ]
    /// 光晕直径（占区域边长）与中心不透明度
    private static let haloDiameter: CGFloat = 0.62
    private static let haloOpacity: Double = 0.16

    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)

            let haloRadius = side * Self.haloDiameter / 2
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - haloRadius, y: center.y - haloRadius, width: haloRadius * 2, height: haloRadius * 2)),
                with: .radialGradient(
                    Gradient(colors: [BrandTheme.accent.opacity(Self.haloOpacity), BrandTheme.accent.opacity(0)]),
                    center: center, startRadius: 0, endRadius: haloRadius
                )
            )

            for spot in Self.spots {
                let d = spot.d * side
                let x = center.x + spot.dx * side
                let y = center.y + spot.dy * side
                context.fill(
                    Path(ellipseIn: CGRect(x: x - d / 2, y: y - d / 2, width: d, height: d)),
                    with: .color(BrandTheme.accent.opacity(spot.opacity))
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}



