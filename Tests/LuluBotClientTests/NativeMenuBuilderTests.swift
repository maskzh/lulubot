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

    @Test("非 cell 整屏宿主必须走脱离宿主的局部快照预览，并按容器边界裁切外扩留白")
    func detachedSnapshotPreviewGeometryForNonCellHost() {
        #expect(!NativeContextMenuPreviewGeometry.usesDetachedSnapshot(isCellHost: true))
        #expect(NativeContextMenuPreviewGeometry.usesDetachedSnapshot(isCellHost: false))

        let container = CGRect(x: 0, y: 0, width: 400, height: 800)
        // 常规位置卡片：四周均匀外扩 8pt，避免圆角裁切底部文字
        let middle = NativeContextMenuPreviewGeometry.snapshotRect(
            anchorRect: CGRect(x: 24, y: 120, width: 168, height: 220),
            containerBounds: container
        )
        #expect(middle == CGRect(x: 16, y: 112, width: 184, height: 236))

        // 贴边卡片：外扩部分自动裁切在容器内，不越界
        let edge = NativeContextMenuPreviewGeometry.snapshotRect(
            anchorRect: CGRect(x: 4, y: 2, width: 168, height: 220),
            containerBounds: container
        )
        #expect(edge == CGRect(x: 0, y: 0, width: 180, height: 230))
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
