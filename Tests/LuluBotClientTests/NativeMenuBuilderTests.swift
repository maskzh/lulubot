#if canImport(AppKit)
import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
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

    @Test("成员菜单每项显示圆形头像：Lead 带副标题与金星，普通成员只有头像，均为原色位图且画布一致")
    func memberMenuAvatarRendering() throws {
        let lead = ProjectMember(
            bot: Bot(id: "lead", name: "总管", agentId: "codex", workspacePath: "/tmp/lead"),
            role: .lead
        )
        let other = ProjectMember(
            bot: Bot(id: "other", name: "成员", agentId: "codex", workspacePath: "/tmp/other"),
            role: .invited
        )
        let menu = NativeMenuBuilder.nsMenu(ProjectNewThreadMenu.model(members: [lead, other]) { _ in })
        #expect(menu.items.count == 3)
        #expect(menu.items[1].isSeparatorItem)

        let leadItem = menu.items[0]
        #expect(leadItem.title == "总管")
        #expect(leadItem.subtitle == L("负责人", "Lead"))
        let leadImage = try #require(leadItem.image)
        #expect(!leadImage.isTemplate)
        #expect(Self.hasOpaquePixel(leadImage))
        #expect(Self.hasGoldPixel(leadImage))

        let otherItem = menu.items[2]
        #expect(otherItem.title == "成员")
        let otherImage = try #require(otherItem.image)
        #expect(!otherImage.isTemplate)
        #expect(Self.hasOpaquePixel(otherImage))
        #expect(!Self.hasGoldPixel(otherImage))

        let canvas = DS.Avatar.menuSide + DS.Avatar.menuCanvasInset * 2
        #expect(leadImage.size == NSSize(width: canvas, height: canvas))
        #expect(otherImage.size == NSSize(width: canvas, height: canvas))
    }

    @Test("自定义头像图片经 remoteFiles 回调优先加载并按原色渲染")
    func customAvatarUsesRemoteFilesLoader() throws {
        let files = RemoteFiles()
        let originalForFiles = BotAvatarImages.loadForFiles
        let originalLoad = BotAvatarImages.load
        defer {
            BotAvatarImages.loadForFiles = originalForFiles
            BotAvatarImages.load = originalLoad
        }
        var requested: [(path: String, files: RemoteFiles)] = []
        var fallbackCalled = false
        BotAvatarImages.loadForFiles = { path, remoteFiles in
            requested.append((path, remoteFiles))
            return Image(nsImage: Self.solidImage(color: Self.customAvatarGreen))
        }
        BotAvatarImages.load = { _ in
            fallbackCalled = true
            return nil
        }
        let bot = Bot(
            id: "img",
            name: "图片",
            agentId: "codex",
            workspacePath: "/tmp/img",
            avatar: "/avatars/img.png"
        )
        let member = ProjectMember(bot: bot, role: .invited)
        let menu = NativeMenuBuilder.nsMenu(
            ProjectNewThreadMenu.model(members: [member], remoteFiles: files) { _ in }
        )
        let image = try #require(menu.items.first?.image)
        #expect(requested.count == 1)
        #expect(requested.first?.path == "/avatars/img.png")
        #expect(requested.first?.files === files)
        #expect(!fallbackCalled)
        #expect(!image.isTemplate)
        #expect(Self.hasPixel(image) { color in
            color.greenComponent > 0.6 && color.redComponent < 0.4 && color.blueComponent < 0.4
        })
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

    /// 测试用自定义头像填充色（固定 sRGB 翠绿，避免动态系统色随外观变化）
    private static let customAvatarGreen = NSColor(srgbRed: 0.1, green: 0.85, blue: 0.2, alpha: 1)

    /// 生成纯色位图作为自定义头像图片源
    private static func solidImage(color: NSColor, side: CGFloat = 8) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        image.unlockFocus()
        return image
    }

    /// 把图标画到位图里，判断是否有明显偏红的像素
    private static func hasRedPixel(_ image: NSImage) -> Bool {
        hasPixel(image) { color in
            color.redComponent > 0.6 && color.greenComponent < 0.45
        }
    }

    /// 把图标画到位图里，判断是否有明显的金黄色像素
    private static func hasGoldPixel(_ image: NSImage) -> Bool {
        hasPixel(image) { color in
            color.redComponent > 0.8 && color.greenComponent > 0.45 && color.blueComponent < 0.25
        }
    }

    /// 把图标画到位图里，判断是否存在任意不透明像素
    private static func hasOpaquePixel(_ image: NSImage) -> Bool {
        hasPixel(image) { _ in true }
    }

    /// 按条件扫描图标位图像素
    private static func hasPixel(_ image: NSImage, where matches: (NSColor) -> Bool) -> Bool {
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
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { continue }
                if matches(color) { return true }
            }
        }
        return false
    }
}
#endif
