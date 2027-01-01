#if os(macOS)
import AppKit
import LuluBotClient
import LuluBotCore
import SwiftUI
import Testing
@testable import LuluBotDesign

@MainActor
@Suite("项目图标角标镂空")
struct ProjectIconTileCutoutTests {
    /// 测试用图标边长
    private static let size: CGFloat = 40
    /// 外围留白（容纳溢出方块的角标）
    private static let inset: CGFloat = 10
    /// 渲染倍率
    private static let scale: CGFloat = 4

    /// 以红底渲染项目图标并取 (x, y) 处像素（坐标相对方块左上角，单位 pt）
    private static func pixel(atX x: CGFloat, y: CGFloat, unreadCount: Int = 0, background: Color = Color(red: 1, green: 0, blue: 0)) throws -> NSColor {
        let lead = Bot(id: "bot-lead", name: "Lead", agentId: "codex", workspacePath: "/tmp/lead", avatar: "🦊")
        let view = ProjectIconTile(name: "测试", lead: lead, size: size, unreadCount: unreadCount)
            .padding(inset)
            .background(background)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        let cgImage = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let color = try #require(rep.colorAt(x: Int((x + inset) * scale), y: Int((y + inset) * scale)))
        return try #require(color.usingColorSpace(.sRGB))
    }

    /// 两个像素在 sRGB 下是否同色（容差覆盖抗锯齿误差）
    private static func isSame(_ a: NSColor, _ b: NSColor) -> Bool {
        abs(a.redComponent - b.redComponent) < 0.01
            && abs(a.greenComponent - b.greenComponent) < 0.01
            && abs(a.blueComponent - b.blueComponent) < 0.01
    }

    @Test("角标与方块之间的缝隙透出所在行底色，而不是铺一圈固定底色")
    func rimGapShowsUnderlyingBackground() throws {
        let badge = Self.size * ProjectIconGeometry.badgeRatio
        let rim = DS.Avatar.stackedRimWidth
        let center = Self.size + Self.size * ProjectIconGeometry.badgeOverhangRatio - badge / 2 - rim
        // 缝隙环中线，沿左上 45° 方向落在方块内部
        let offset = (badge / 2 + rim / 2) / 2.squareRoot()
        let gap = try Self.pixel(atX: center - offset, y: center - offset)
        let background = try Self.pixel(atX: -Self.inset / 2, y: -Self.inset / 2)
        #expect(Self.isSame(gap, background))

        // 方块本体仍叠着中性灰，不被误挖
        let tile = try Self.pixel(atX: Self.size / 4, y: Self.size / 4)
        #expect(!Self.isSame(tile, background))
    }

    @Test("未读数字挂在图标右上角，无未读时不显示")
    func unreadBadgeSitsOnTopTrailingCorner() throws {
        let green = Color(red: 0, green: 1, blue: 0)
        // 取胶囊圆心正下方、避开白色数字字形的位置
        let below = DS.Control.unreadBadgeHeight * 0.4
        let badge = try Self.pixel(atX: Self.size, y: below, unreadCount: 3, background: green)
        #expect(badge.redComponent > 0.8 && badge.greenComponent < 0.4)
        let plain = try Self.pixel(atX: Self.size, y: below, background: green)
        #expect(!(plain.redComponent > 0.8 && plain.greenComponent < 0.4))
    }
}
#endif
