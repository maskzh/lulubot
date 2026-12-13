#if canImport(AppKit)
import AppKit
import LuluBotDesign
import Testing

@MainActor
@Suite("原生菜单构建")
struct NativeMenuBuilderTests {
    @Test("删除类菜单项的图标与文字一样标红，普通项图标保持模板色")
    func destructiveItemIconIsRed() throws {
        let menu = NativeMenuBuilder.nsMenu(MenuModel(elements: [
            .action(title: "在新窗口中打开", icon: .systemImage("macwindow")) {},
            .action(title: "删除群聊", icon: .systemImage("trash"), role: .destructive) {}
        ]))
        let normal = try #require(menu.items.first { $0.title == "在新窗口中打开" }?.image)
        let destructive = try #require(menu.items.first { $0.title == "删除群聊" }?.image)
        #expect(normal.isTemplate)
        #expect(!destructive.isTemplate)
        #expect(Self.hasRedPixel(destructive))
    }

    /// 把图标画到位图里，判断是否有明显偏红的像素
    private static func hasRedPixel(_ image: NSImage) -> Bool {
        let side = Int(ceil(max(image.size.width, image.size.height)))
        guard side > 0, let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return false }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        for x in 0..<side {
            for y in 0..<side {
                guard let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.5 else { continue }
                if color.redComponent > 0.6, color.greenComponent < 0.45 { return true }
            }
        }
        return false
    }
}
#endif
