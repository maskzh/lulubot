import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

// Agent 品牌图标来自 LobeHub Icons（MIT License）：https://github.com/lobehub/lobe-icons
// 使用 claudecode-color / antigravity-color 彩色 SVG 与 codex 单色 SVG 转出的矢量 PDF。

/// 缓存本地头像图片，避免视图刷新时反复读盘解码
@MainActor
enum AvatarImageCache {
    private static var cache: [String: NSImage] = [:]

    static func image(at path: String) -> NSImage? {
        if let cached = cache[path] { return cached }
        // 远程时后台下载头像
        guard let local = RemoteFiles.shared.cached(path) else {
            Task { await RemoteFiles.shared.fetch(URL(fileURLWithPath: path)) }
            return nil
        }
        guard let loaded = NSImage(contentsOfFile: local) else { return nil }
        cache[path] = loaded
        return loaded
    }
}


/// 外部 Agent 品牌图标（LobeHub Icons 官方矢量标识）
struct AgentBrandIcon: View {
    let agent: ExternalAgent
    var size: CGFloat = 22

    var body: some View {
        switch brandKind {
        case .claude:
            Image("AgentClaudeCode")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)

        case .codex:
            // 单色云朵按模板图渲染，深色模式自动取主色（白），浅色模式取黑
            Image("AgentCodex")
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
                .foregroundStyle(.primary)

        case .antigravity:
            Image("AgentAntigravity")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)

        case .generic:
            ZStack {
                Circle()
                    .fill(BrandTheme.accent.opacity(0.16))
                Image(systemName: "terminal")
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(BrandTheme.accent)
            }
            .frame(width: size, height: size)
        }
    }

    private enum BrandKind {
        case claude, codex, antigravity, generic
    }

    private var brandKind: BrandKind {
        let key = "\(agent.id) \(agent.name)".lowercased()
        if key.contains("claude") { return .claude }
        if key.contains("codex") || key.contains("openai") { return .codex }
        if key.contains("agy") || key.contains("antigravity") { return .antigravity }
        switch agent.integration {
        case .claudeCode: return .claude
        case .codex: return .codex
        case .agy: return .antigravity
        }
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



